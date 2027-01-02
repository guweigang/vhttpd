import {beginCapacity} from './cloud/capacity.mjs';
import {resourceTransaction} from './cloud/storage.mjs';
// Logical environment snapshots only. A manifest is published after all payloads
// and the read transaction succeed. Caller-supplied paths never reach storage.
import fs from 'node:fs';
import path from 'node:path';
import {VxCloudError} from './config.mjs';
import {hmacSha256, randomHex, sha256Hex, timingSafeEqual} from './crypto.mjs';

const idPattern = /^snap_[0-9a-f]{32}$/;
const partition = 'app_id = $1 AND env_id = $2';
const docWhere = partition + ' AND collection_name = $3 AND doc_id = $4';
const bad = () => new VxCloudError('BACKUP_DAMAGED',409);
const changed = () => new VxCloudError('PREVIEW_CHANGED',409);
const sign = (config,text) => Buffer.from(hmacSha256(config.masterKey,'vxcloud-snapshot-v1:' + text)).toString('hex');
const write = (file,bytes) => fs.writeFileSync(file,bytes,{flag:'wx',mode:0o600});
const summary = snapshot => ({
  id:snapshot.id, created:snapshot.created, bytes:snapshot.bytes,
  automatic:!!snapshot.scheduledFor, scheduledFor:snapshot.scheduledFor || 0,
  documents:snapshot.documents.length, files:snapshot.files.length,
});
function readManifest(root,id,keys,config) {
  const file = path.join(root,id,'manifest.json');
  if (!fs.existsSync(file)) throw new VxCloudError('BACKUP_NOT_FOUND',404);
  try {
    const {text,signature} = JSON.parse(fs.readFileSync(file,'utf8'));
    if (!timingSafeEqual(sign(config,text),signature)) throw bad();
    const data = JSON.parse(text);
    if (data.version !== 1 || data.id !== id || data.project !== keys[0] || data.env !== keys[1]) throw bad();
    return data;
  } catch { throw bad(); }
}

export function captureAutomatic(db,keys,options,config,storage,scheduledFor) {
  return capture(path.join(config.dataRoot,'backups',...keys),db,keys,options,config,storage,scheduledFor);
}

async function capture(root,db,keys,options,config,storage,scheduledFor = 0) {
  const id = 'snap_' + randomHex(16), dir = path.join(root,id);
  const snapshot = {version:1,id,scheduledFor,project:keys[0],env:keys[1],created:Date.now(),bytes:0,documents:[],files:[]};
  fs.mkdirSync(dir,{recursive:true,mode:0o700});
  function save(bytes) {
    snapshot.bytes += bytes.length;
    if (snapshot.bytes > 67108864) throw new VxCloudError('BACKUP_LIMIT',413);
    const hash = sha256Hex(bytes);
    const file = path.join(dir,hash);
    if (!fs.existsSync(file)) write(file,bytes);
    return hash;
  }
  try {
    await db.transaction(async tx => {
      await tx.query('SET TRANSACTION ISOLATION LEVEL SERIALIZABLE',[],options);
      const docs = await tx.query('SELECT collection_name, doc_id FROM wcf_documents WHERE ' + partition + ' LIMIT 501',keys,options);
      const files = await tx.query('SELECT file_id, cloud_path, owner_id, object_key, size_bytes, sha256 FROM wcf_files WHERE ' + partition + ' LIMIT 101',keys,options);
      if (docs.rows.length > 500 || files.rows.length > 100) throw new VxCloudError('BACKUP_LIMIT',413);
      for (const {collection_name:collection,doc_id:id} of docs.rows) {
        const value = await tx.query('SELECT body::text AS document FROM wcf_documents WHERE ' + docWhere,[...keys,collection,id],options);
        if (!value.rows.length) throw changed();
        snapshot.documents.push({collection,id,hash:save(Buffer.from(value.rows[0].document))});
      }
      for (const row of files.rows) {
        const hash = save(await storage.readBlob({},row));
        snapshot.files.push({id:row.file_id,owner:row.owner_id,path:row.cloud_path,hash});
      }
    },options);
    const text = JSON.stringify(snapshot);
    write(path.join(dir,'manifest.json'),JSON.stringify({text,signature:sign(config,text)}));
    return summary(snapshot);
  } catch (e) {
    try { fs.rmSync(dir,{recursive:true,force:true}); } catch {}
    throw e;
  }
}

function readPayload(root,snapshot,item) {
  const file = path.join(root,snapshot.id,item.hash);
  if (!fs.existsSync(file)) throw bad();
  const bytes = fs.readFileSync(file);
  if (sha256Hex(bytes) !== item.hash) throw bad();
  return bytes;
}

export function verifyAutomatic(config,keys,id) {
  const root = path.join(config.dataRoot,'backups',...keys);
  const snapshot = readManifest(root,id,keys,config);
  if (!snapshot.scheduledFor) throw bad();
  for (const item of [...snapshot.documents,...snapshot.files]) readPayload(root,snapshot,item);
}

async function recover(root,snapshot,body,apply,db,keys,options,storage,config) {
  const payload = item => readPayload(root,snapshot,item);
  if (apply && !['missing','replace'].includes(body.mode)) throw new VxCloudError('INVALID_RESTORE_MODE');
  return resourceTransaction(db,options,async (tx,hooks) => {
    await tx.query('SET TRANSACTION ISOLATION LEVEL SERIALIZABLE',[],options);
    const verify=apply && await beginCapacity(tx,keys,'database',config.databaseBytes,options);
    const pending = [], revisions = [], counts = {missing:0,conflicts:0,unchanged:0};
    const lock = apply ? ' FOR UPDATE' : '';
    for (const item of snapshot.documents) {
      const {rows} = await tx.query('SELECT body::text AS document FROM wcf_documents WHERE ' + docWhere + lock,
        [...keys,item.collection,item.id],options);
      const hash = rows.length ? sha256Hex(rows[0].document) : '';
      plan(item,hash,hash);
    }
    for (const item of snapshot.files) {
      const {rows} = await tx.query('SELECT object_key, sha256 FROM wcf_files WHERE ' + partition + ' AND file_id = $3' + lock,
        [...keys,item.id],options);
      plan(item,rows[0]?.sha256 || '',rows[0]?.object_key || '');
    }
    function plan(item,hash,revision) {
      revisions.push(revision);
      if (hash === item.hash) counts.unchanged++;
      else {
        counts[hash ? 'conflicts' : 'missing']++;
        if (!hash || body.mode === 'replace') pending.push({item,exists:!!hash});
      }
    }
    const token = sha256Hex(JSON.stringify([snapshot.id,...revisions]));
    if (!apply) {
      for (const item of [...snapshot.documents,...snapshot.files]) payload(item);
      return {...counts,token};
    }
    if (body.token !== token) throw changed();
    for (const {item,exists} of pending) {
      const bytes = payload(item);
      if (item.collection) {
        const params = [...keys,item.collection,item.id,bytes.toString('utf8')];
        if (exists) await tx.execute('UPDATE wcf_documents SET body = $5::jsonb WHERE ' + docWhere,params,options);
        else await tx.execute('INSERT INTO wcf_documents (app_id,env_id,collection_name,doc_id,body) VALUES ($1,$2,$3,$4,$5::jsonb)',params,options);
      } else {
        // Join the outer transaction. Defer removal of the previous object
        // until every metadata change has committed successfully.
        const scope = {
          appId:keys[0],env:keys[1],identity:{OPENID:item.owner},driver:'pgsql',check(){},
          query:(sql,params) => tx.query(sql,params,options),
          execute:(sql,params) => tx.execute(sql,params,options),
          transaction:callback => callback(scope),
        };
        if (sha256Hex(item.owner + '\0' + item.path) !== item.id) throw bad();
        await storage.uploadFile(scope,{cloudPath:item.path,fileContent:bytes},{createOnly:!exists,...hooks});
      }
    }
    await verify?.();
    return {...counts,restored:pending.length};
  });
}

export async function backupAction(action,body,db,keys,options,config,storage) {
  const root = path.join(config.dataRoot,'backups',...keys);
  if (action === 'backup') return capture(root,db,keys,options,config,storage);
  if (action === 'backups') {
    const items = [];
    if (fs.existsSync(root)) {
      for (const id of fs.readdirSync(root)) {
        if (!idPattern.test(id) || !fs.existsSync(path.join(root,id,'manifest.json'))) continue;
        try { items.push(summary(readManifest(root,id,keys,config))); }
        catch { items.push({id,damaged:true}); }
      }
    }
    return {items:items.sort((a,b) => (b.created || 0) - (a.created || 0))};
  }
  if (typeof body.id !== 'string' || !idPattern.test(body.id)) throw new VxCloudError('INVALID_BACKUP_ID');
  if (action === 'discard') {
    const dir = path.join(root,body.id);
    if (!fs.existsSync(path.join(dir,'manifest.json'))) throw new VxCloudError('BACKUP_NOT_FOUND',404);
    fs.rmSync(dir,{recursive:true,force:true});
    return {deleted:true};
  }
  return recover(root,readManifest(root,body.id,keys,config),body,action === 'restore',db,keys,options,storage,config);
}
