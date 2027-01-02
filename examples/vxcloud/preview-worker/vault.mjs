import fs from 'node:fs';
import {pathToFileURL} from 'node:url';
import {vault,partition} from '../cli/vault.mjs';
export {vault,partition};

if(process.argv[1]&&pathToFileURL(process.argv[1]).href===import.meta.url){
  process.umask(0o077);
  const [op,owner,project,env,appid]=process.argv.slice(2);
  const scope={owner,project,env,appid};
  try{
    const keys=vault(process.env.VXCLOUD_CI_VAULT,process.env.VXCLOUD_CI_KEY_FILE);
    if(op==='import'){
      const input=fs.readFileSync(0);
      try{keys.put(scope,input)}finally{input.fill(0)}
    }else if(op==='remove')keys.remove(scope);
    else throw Error();
    console.log(op,partition(scope));
  }catch{console.error('CI key operation failed. Check scope, permissions and key format.');process.exitCode=1}
}
