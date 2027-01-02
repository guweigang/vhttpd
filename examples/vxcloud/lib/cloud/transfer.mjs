import fs from 'node:fs';
import path from 'node:path';
import {createHash,randomUUID} from 'node:crypto';
import {CloudError,invalid} from './errors.mjs';

export const partBytes = 384*1024;
export const transferLimit = 10*1024*1024;
export const digest = bytes=>createHash('sha256').update(bytes).digest('hex');
export function manifest(bytes,verifiedDigest) {
  const parts = [];
  for (let i=0;i<bytes.length;i+=partBytes) parts.push(digest(bytes.subarray(i,i+partBytes)));
  return {size:bytes.length,sha:verifiedDigest ?? digest(bytes),parts};
}
export function validate(meta,limit=transferLimit) {
  const valid = s=>typeof s==='string' && /^[a-f0-9]{64}$/.test(s);
  if (!Number.isSafeInteger(meta.size) || meta.size<0 || !valid(meta.sha) ||
      !Array.isArray(meta.parts) || meta.parts.length!==Math.ceil(meta.size/partBytes) ||
      !meta.parts.every(valid)) invalid('invalid transfer manifest');
  if (meta.size>Math.min(limit,transferLimit)) throw new CloudError('FILE_TOO_LARGE');
}

// Same checkpoint format on the uploading server and the downloading CLI.
// Only derived keys and integer part numbers become filesystem components.
export function checkpoint(root,scope,meta,{replaceStale=false,existingOnly=false}={}) {
  const legacy = digest(JSON.stringify([...scope,meta.size,meta.sha,meta.parts]));
  fs.mkdirSync(root,{recursive:true,mode:0o700});
  // Only the server opts in. Resume legacy checkpoints using their original ID.
  // Prefix binds replacement to project, environment, owner and logical path.
  const prefix = digest(JSON.stringify(scope)).slice(0,32);
  const id = replaceStale && !fs.existsSync(path.join(root,legacy))
    ? prefix + legacy.slice(0,32) : legacy;
  const dir = path.join(root,id);
  if(existingOnly && !fs.existsSync(dir))throw new CloudError('PART_MISSING');
  let count=0;
  for (const item of existingOnly ? [] : fs.readdirSync(root)) {
    if (!/^[a-f0-9]{64}$/.test(item)) continue;
    const target = path.join(root,item);
    try {
      const age = Date.now()-fs.statSync(target).mtimeMs;
      // Keep resumable data for 24 h. Superseded manifests for this exact
      // path get a grace period of four 30-second grants.
      const superseded = replaceStale && item!==id && item.startsWith(prefix) && age>120000;
      if (age>86400000 || superseded) fs.rmSync(target,{recursive:true,force:true});
      else count++;
    } catch {}
  }
  if (count>=16 && !fs.existsSync(dir)) throw new CloudError('TRANSFER_LIMIT');
  fs.mkdirSync(dir,{recursive:true,mode:0o700});
  function verify(i,bytes) {
    if (!Number.isInteger(i) || i<0 || i>=meta.parts.length ||
        bytes.length!==Math.min(partBytes,meta.size-i*partBytes) ||
        digest(bytes)!==meta.parts[i]) throw new CloudError('PART_CORRUPTED');
    return bytes;
  }
  function read(i) {
    return verify(i,Buffer.from(fs.readFileSync(path.join(dir,String(i)))));
  }
  return {
    missing() {
      const missing=[];
      for (let i=0;i<meta.parts.length;i++) {
        try { read(i); } catch { missing.push(i); }
      }
      return missing;
    },
    save(i,bytes) {
      verify(i,bytes);
      const tmp=path.join(dir,randomUUID());
      fs.writeFileSync(tmp,bytes,{flag:'wx',mode:0o600});
      fs.renameSync(tmp,path.join(dir,String(i)));
    },
    assemble({verifyWhole=true}={}) {
      const bytes=Buffer.alloc(meta.size);
      for (let i=0;i<meta.parts.length;i++) {
        if (!fs.existsSync(path.join(dir,String(i)))) throw new CloudError('PART_MISSING');
        bytes.set(read(i),i*partBytes);
      }
      if (verifyWhole && digest(bytes)!==meta.sha) throw new CloudError('FILE_CORRUPTED');
      return bytes;
    },
    clear() { try { fs.rmSync(dir,{recursive:true,force:true}); } catch {} }
  };
}
