import {constants,generateKeyPairSync,privateDecrypt,createDecipheriv,randomBytes} from 'node:crypto';
import {partition} from './vault.mjs';

// Only the Worker holds the transport private key. A challenge is valid for
// one mutation, one owner/project/environment/AppID and one vault revision.
export function enrollment(keys){
  const {publicKey,privateKey}=generateKeyPairSync('rsa',{modulusLength:3072});
  const spki=publicKey.export({format:'der',type:'spki'}).toString('base64');
  const pending=new Map();
  function expire(){
    for(const [id,ch] of pending)if(Date.now()>=ch.until)pending.delete(id);
  }
  function challenge(scope){
    expire();
    const id=partition(scope);
    if(pending.size>=512&&!pending.has(id))throw Error('BUSY');
    const stamp=randomBytes(32).toString('hex');
    const aad=JSON.stringify(['vx-ci-import-v1',scope.owner,scope.project,scope.env,scope.appid,stamp]);
    pending.set(id,{stamp,aad,until:Date.now()+180000,version:keys.version(scope)});
    return {stamp,spki,aad,configured:keys.has(scope)};
  }
  function update(scope,body){
    const id=partition(scope),ch=pending.get(id);
    if(!ch||body.stamp!==ch.stamp||ch.until<=Date.now()||keys.version(scope)!==ch.version)
      throw Error('KEY_CHALLENGE_EXPIRED');
    pending.delete(id);
    if(body.action==='keyRemove'){
      if(!keys.has(scope))throw Error('KEY_REQUIRED');
      keys.remove(scope);
      return;
    }
    let secret,clear,first;
    try{
      const wrapped=Buffer.from(body.wrapped,'base64');
      const iv=Buffer.from(body.iv,'base64'),box=Buffer.from(body.box,'base64');
      if(wrapped.length!==384||iv.length!==12||box.length<=16||box.length>16400)throw Error();
      secret=privateDecrypt({key:privateKey,oaepHash:'sha256',padding:constants.RSA_PKCS1_OAEP_PADDING},wrapped);
      const decipher=createDecipheriv('aes-256-gcm',secret,iv);
      decipher.setAAD(Buffer.from(ch.aad));
      decipher.setAuthTag(box.subarray(-16));
      first=decipher.update(box.subarray(0,-16));
      clear=Buffer.concat([first,decipher.final()]);
      keys.put(scope,clear);
    }catch{throw Error('KEY_IMPORT_FAILED')}
    finally{secret?.fill(0);first?.fill(0);clear?.fill(0)}
  }
  return {challenge,update,expire};
}
