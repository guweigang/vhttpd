// Imports from operator stdin or a sealed browser envelope. Keep the wrapping key in a separate read-only secret mount.
import fs from 'node:fs';
import path from 'node:path';
import {createCipheriv,createDecipheriv,randomBytes,createHash,createPrivateKey} from 'node:crypto';


export function partition({owner,project,env,appid}){
  if(![owner,project,env].every(x=>typeof x==='string'&&/^[\w-]{1,96}$/.test(x))||
    typeof appid!=='string'||!/^wx[a-f0-9]{16}$/i.test(appid))throw Error('INVALID_SCOPE');
  return createHash('sha256').update(JSON.stringify(['vx-preview-v1',owner,project,env,appid])).digest('hex');
}
export function vault(root,keyFile){
  if(!path.isAbsolute(root)||!path.isAbsolute(keyFile)||fs.statSync(keyFile).mode&0o077)throw Error('PRIVATE_FILE_REQUIRED');
  const master=fs.readFileSync(keyFile);
  if(master.length!==32)throw Error('INVALID_VAULT_KEY');
  const file=id=>path.join(root,id+'.sealed');
  return {
    version(scope){
      const filename=file(partition(scope));
      return fs.existsSync(filename)?createHash('sha256').update(fs.readFileSync(filename)).digest('hex'):'';
    },
    has:scope=>fs.existsSync(file(partition(scope))),
    remove:scope=>fs.unlinkSync(file(partition(scope))),
    put(scope,bytes){
      if(bytes.length>16384||!/^-----BEGIN (RSA )?PRIVATE KEY-----[\r\nA-Za-z0-9+/=]+-----END (RSA )?PRIVATE KEY-----\s*$/.test(bytes.toString('utf8'))||createPrivateKey(bytes).asymmetricKeyType!=='rsa')throw Error('INVALID_CI_KEY');
      const id=partition(scope),iv=randomBytes(12);
      const c=createCipheriv('aes-256-gcm',master,iv);
      c.setAAD(Buffer.from(id));
      const body=Buffer.concat([iv,c.update(bytes),c.final(),c.getAuthTag()]);
      const tmp=file(id)+'.'+randomBytes(10).toString('hex');
      fs.writeFileSync(tmp,body,{mode:0o600,flag:'wx'});
      fs.renameSync(tmp,file(id));
    },
    read(scope){
      const id=partition(scope),body=fs.readFileSync(file(id));
      const d=createDecipheriv('aes-256-gcm',master,body.subarray(0,12));
      d.setAAD(Buffer.from(id));d.setAuthTag(body.subarray(-16));
      return Buffer.concat([d.update(body.subarray(12,-16)),d.final()]);
    }
  };
}
