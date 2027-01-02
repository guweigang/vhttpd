import {retryDatabase} from './cloud/serialization.mjs';
import {beginCapacity,capacityStatus} from './cloud/capacity.mjs';
import {health} from './monitoring.mjs';
import {accessSettings} from './collection-access.mjs';
import {audited,auditPage,policy,resourceUsage} from './operations.mjs';
import {resourceTransaction} from './cloud/storage.mjs';
import {documentSearch} from './cloud/database.mjs';
import {backupAction} from './backups.mjs';
// Console-only resource APIs. Always bind both partition keys from the owned
// environment. Do not accept a SQL identifier, object key or identity from UI.
import {randomUUID} from 'node:crypto';
import {VxCloudError} from './config.mjs';
import {requireOwnedEnv} from './control-plane.mjs';
import {sha256Hex} from './crypto.mjs';
import {CloudError, encode, name, record} from './cloud/errors.mjs';

const pageSize = 20;
const missing = () => new VxCloudError('RESOURCE_NOT_FOUND', 404);
const conflict = () => new VxCloudError('RESOURCE_CHANGED', 409);
function page(rows, key) {
  const items = rows.slice(0, pageSize);
  return {items, next:rows.length > pageSize ? items[items.length - 1][key] : ''};
}
function cursor(value) {
  return value == null || value === '' ? '' : name(value, 'cursor');
}

async function importDocuments(body, db, params, options, config) {
  if (!Array.isArray(body.rows) || !body.rows.length || body.rows.length > 500) throw new VxCloudError('INVALID_BATCH');
  const ids = new Set();
  const entries = body.rows.map((row, index) => {
    if (!record(row)) throw new VxCloudError('INVALID_DOCUMENT');
    const id = name(row._id === undefined ? randomUUID() : row._id, 'document id');
    if (ids.has(id)) throw new VxCloudError('DUPLICATE_ID',409,'第 ' + (index+1) + ' 行的 _id 重复');
    ids.add(id);
    return [id,encode({...row,_id:id},config.documentLimitBytes)];
  });
  await retryDatabase(()=>db.transaction(async tx => {
    const verify=await beginCapacity(tx,params.slice(0,2),'database',config.databaseBytes,options);
    for (const [id,text] of entries) {
      const added = await tx.query(`INSERT INTO wcf_documents (app_id,env_id,collection_name,doc_id,body)
        VALUES ($1,$2,$3,$4,$5::jsonb) ON CONFLICT (app_id,env_id,collection_name,doc_id) DO NOTHING RETURNING doc_id`,
        [...params,id,text],options);
      if (!added.rows.length) throw new VxCloudError('DUPLICATE_ID',409,'已有文档 ' + id + '，整批未导入');
    }
    await verify?.();
  },options));
  return {imported:entries.length};
}

async function documents(action, body, db, keys, options, config) {
  const partition = 'app_id = $1 AND env_id = $2';
  if (action === 'collections') {
    const result = await db.query(`SELECT collection_name, count(*) AS total FROM wcf_documents
      WHERE ${partition} AND collection_name > $3 GROUP BY collection_name ORDER BY collection_name LIMIT 21`,
      [...keys, cursor(body.after)], options);
    return page(result.rows, 'collection_name');
  }
  const collection = name(body.collection, 'collection');
  const scope = partition + ' AND collection_name = $3';
  const params = [...keys, collection];
  if (action === 'import') return importDocuments(body,db,params,options,config);
  if (action==='access' || action==='access-set') return accessSettings(db,params,options,action==='access-set'?body:null);
  if (action === 'documents' || action === 'export') {
    const bindings = [...params, cursor(body.after)];
    const search = documentSearch(bindings,body.filter);
    const preview = action === "documents" && config.documentPreview ? ", LEFT(body::text, 180) AS preview" : "";
    const result = await db.query(`SELECT doc_id${preview} FROM wcf_documents
      WHERE ${scope} AND doc_id > $4${search} ORDER BY doc_id LIMIT 21`, bindings, options);
    const batch = page(result.rows,'doc_id');
    if (action === 'export') {
      let bytes = 0;
      for (const item of batch.items) {
        const row = await db.query(`SELECT body::text AS document FROM wcf_documents WHERE ${scope} AND doc_id = $4`,
          [...params,item.doc_id],options);
        if (!row.rows.length) throw conflict();
        item.text = row.rows[0].document;
        bytes += Buffer.byteLength(item.text);
        if (bytes >= 1048576 && item !== batch.items[batch.items.length-1]) {
          batch.items.length = batch.items.indexOf(item)+1;
          batch.next = item.doc_id;
          break;
        }
      }
    }
    return batch;
  }
  const id = name(action === 'create' && !body.id ? randomUUID() : body.id, 'document id');
  const filter = scope + ' AND doc_id = $4';
  params.push(id);
  const read = async (conn, lock) => {
    const res = await conn.query(`SELECT body::text AS document FROM wcf_documents WHERE ${filter}` +
      (lock ? ' FOR UPDATE' : ''), params, options);
    if (!res.rows.length) return null;
    const text = res.rows[0].document;
    return {id, text, revision:sha256Hex(text)};
  };
  if (action === 'read') {
    const value = await read(db, false);
    if (!value) throw missing();
    return value;
  }
  let text;
  if (action !== 'remove') {
    if (!record(body.document) || (Object.hasOwn(body.document,'_id') && body.document._id !== id)) {
      throw new VxCloudError('INVALID_DOCUMENT');
    }
    text = encode({...body.document, _id:id}, config.documentLimitBytes);
  }
  await retryDatabase(()=>db.transaction(async tx => {
    const verify=await beginCapacity(tx,keys,'database',config.databaseBytes,options);
    const current = await read(tx, true);
    if (action === 'create') {
      if (current) throw conflict();
      const added = await tx.query(`INSERT INTO wcf_documents (app_id,env_id,collection_name,doc_id,body)
        VALUES ($1,$2,$3,$4,$5::jsonb) ON CONFLICT (app_id,env_id,collection_name,doc_id) DO NOTHING RETURNING doc_id`,
        [...params, text], options);
      if (!added.rows.length) throw conflict();
      await verify?.();
      return;
    }
    if (!current) throw missing();
    if (current.revision !== body.revision) throw conflict();
    if (action === 'remove') await tx.execute('DELETE FROM wcf_documents WHERE ' + filter, params, options);
    else if (action === 'update') await tx.execute('UPDATE wcf_documents SET body = $5::jsonb WHERE ' + filter, [...params, text], options);
    else throw missing();
    await verify?.();
  }, options));
  return {id};
}

async function storage(action, body, db, keys, options, config, service) {
  const [appId, env] = keys;
  const scope = {
    appId, env, driver:config.driver, identity:{OPENID:'console:' + env}, check() {},
    query:(sql, params) => db.query(sql, params, options),
    transaction:callback => db.transaction(tx => callback({...scope,
      query:(sql, params) => tx.query(sql, params, options),
      execute:(sql, params) => tx.execute(sql, params, options),
    }), options),
  };
  if (action === 'fileImport') {
    if (!Array.isArray(body.rows) || !body.rows.length || body.rows.length > 50) throw new VxCloudError('INVALID_BATCH');
    const paths = new Set();
    const files = body.rows.map(item => {
      if (!record(item) || typeof item.path !== 'string' || typeof item.base64 !== 'string') throw new VxCloudError('INVALID_FILE');
      if (paths.has(item.path)) throw new VxCloudError('DUPLICATE_PATH',409);
      paths.add(item.path);
      const fileContent = Buffer.from(item.base64,'base64');
      if (fileContent.toString('base64') !== item.base64) throw new VxCloudError('INVALID_FILE');
      return {cloudPath:item.path,fileContent};
    });
    await resourceTransaction(db,options,async (conn,hooks) => {
      const tx = {...scope,transaction:callback => callback(tx),
        query:(sql,params) => conn.query(sql,params,options),
        execute:(sql,params) => conn.execute(sql,params,options)};
      for (const file of files) await service.uploadFile(tx,file,{createOnly:true,...hooks});
    });
    return {imported:files.length};
  }
  if (action === 'fileExport') {
    const {rows} = await db.query(`SELECT file_id, cloud_path, size_bytes, sha256, object_key FROM wcf_files
      WHERE app_id = $1 AND env_id = $2 AND file_id > $3 ORDER BY file_id LIMIT 21`, [...keys, cursor(body.after)], options);
    const items = [];
    let total = 0;
    for (const row of rows) {
      if (items.length >= 20 || (items.length && total + Number(row.size_bytes) > 1048576)) break;
      const data = await service.readBlob(scope,row);
      total += data.length;
      items.push({path:row.cloud_path,base64:data.toString('base64')});
    }
    return {items,next:items.length < rows.length ? rows[items.length-1].file_id : ''};
  }
  if (action === 'files') {
    const {rows} = await db.query(`SELECT file_id, cloud_path, size_bytes, sha256, owner_id, object_key FROM wcf_files
      WHERE app_id = $1 AND env_id = $2 AND file_id > $3 ORDER BY file_id LIMIT 21`, [...keys, cursor(body.after)], options);
    const {items, next} = page(rows, 'file_id');
    return {next, maxBytes:config.storageMaxFileBytes, items:items.map(row => ({
      fileID:service.externalID(scope, row.file_id), path:row.cloud_path, bytes:Number(row.size_bytes),
      sha256:row.sha256, revision:sha256Hex(row.object_key), owner:row.owner_id,
    }))};
  }
  if (action === 'upload') {
    if (typeof body.base64 !== 'string') throw new VxCloudError('INVALID_FILE');
    const fileContent = Buffer.from(body.base64, 'base64');
    if (fileContent.toString('base64') !== body.base64) throw new VxCloudError('INVALID_FILE');
    return service.uploadFile(scope, {cloudPath:body.path, fileContent}, {createOnly:true});
  }
  const id = service.parseID(scope, body.fileID);
  const {rows} = await db.query('SELECT owner_id, object_key FROM wcf_files WHERE app_id = $1 AND env_id = $2 AND file_id = $3',
    [...keys, id], options);
  if (!rows.length) throw missing();
  if (body.revision !== sha256Hex(rows[0].object_key)) throw conflict();
  // The project owner manages all files in this environment. SDK operations
  // still enforce the actual object's owner and namespace, including on delete.
  scope.identity.OPENID = rows[0].owner_id;
  const request = {fileList:[body.fileID]};
  const expected = {expectedKey:rows[0].object_key};
  if (action === 'delete') {
    const result = await service.deleteFile(scope, request, expected);
    if (result.fileList[0].status) throw missing();
    return {deleted:true};
  }
  if (action !== 'download') throw missing();
  const result = await service.getTempFileURL(scope, {fileList:[{fileID:body.fileID,maxAge:120}]}, expected);
  if (result.fileList[0].status) throw missing();
  return {url:result.fileList[0].tempFileURL};
}

export async function manageResource(db, userId, action, body, config, runtime, requestId) {
  const env = await requireOwnedEnv(db, userId, body.env_id, config);
  if (env.status !== 'active') throw missing();
  const keys = [env.project_id, env.env_id], options = {timeoutMs:config.databaseTimeoutMs};
  if (action === 'audit') return auditPage(db,env,body,config);
  if (action === 'health') return health(db,env,config);
  if (action === 'usage') return resourceUsage(db,env,config);
  if (action === 'policy') return policy(db,env,body,config);
  async function execute() {
    if (action === 'policy-set') return policy(db,env,body,config,true);
    if (['backup','backups','preview','restore','discard'].includes(action)) {
      return await backupAction(action,body,db,keys,options,config,runtime.storageForEnvironment(...keys));
    }
    if (['files','upload','download','delete','fileImport','fileExport'].includes(action)) {
      const service = runtime.storageForEnvironment(env.project_id, env.env_id);
      return await storage(action, body, db, keys, options, config, service);
    }
    return await documents(action, body, db, keys, options, config);
  }
  try {
    if (['access','collections','documents','files','backups'].includes(action)) return await execute();
    return await audited(db,config,env,userId,'console',requestId,
      action === 'policy-set' ? 'policy.set' : action,body,execute);
  } catch (e) {
    if (!(e instanceof CloudError)) throw e;
    if (capacityStatus(e.code)) throw new VxCloudError(e.code,capacityStatus(e.code));
    if (e.code === 'FILE_NOT_FOUND') throw missing();
    if (e.code === 'FILE_CHANGED') throw conflict();
    throw new VxCloudError(e.code, e.code === 'FILE_TOO_LARGE' ? 413 : e.code === 'INVALID_PARAM' ? 400 : 500);
  }
}
