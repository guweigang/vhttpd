import {spawn,execFile} from 'node:child_process';
import {nonce} from '../cli/preview-session.mjs';

export function runContainer({scope,origin,run,bytes,key,signal}){
  const name='vxpreview-'+nonce().slice(0,24);
  if(signal.aborted)throw Error('STOPPED');
  const network=process.env.VXCLOUD_CI_NETWORK;
  if(!network||!/^[a-zA-Z0-9_-]+$/.test(network)||['host','bridge','default'].includes(network))throw Error('MISSING_CI_NETWORK');
  const image=process.env.VXCLOUD_CI_IMAGE||'vxcloud-ci:2.1.31';
  if(!/^[a-z0-9][a-z0-9./_:@-]+$/.test(image))throw Error('INVALID_IMAGE');
  return new Promise((resolve,reject)=>{
    const child=spawn('docker',['run','--pull=never','--rm','-i','--name',name,'--network',network,
      '--user','1000:1000','--read-only','--cap-drop=ALL','--security-opt=no-new-privileges',
      '--tmpfs','/tmp:rw,nosuid,nodev,size=384m,mode=1777','--memory=1536m','--cpus=2','--pids-limit=128',
      '--log-driver=none',image],{stdio:['pipe','pipe','ignore']});
    let tail='';
    const abort=()=>{
      child.kill();
      execFile('docker',['rm','-f',name],{timeout:10000},()=>{});
    };
    const timer=setTimeout(abort,180000);
    signal.addEventListener('abort',abort,{once:true});
    child.stdin.on('error',()=>{});
    child.on('error',()=>reject(Error('CI_UNAVAILABLE')));
    child.stdout.on('data',chunk=>{tail=(tail+chunk.toString()).slice(-800000)});
    child.on('close',code=>{
      clearTimeout(timer);
      signal.removeEventListener('abort',abort);
      const match=/\nVXQR ([a-zA-Z0-9+/=]+)\n$/.exec(tail);
      if(code!==0||!match||signal.aborted)return reject(Error('CI_FAILED'));
      resolve(Buffer.from(match[1],'base64'));
    });
    child.stdin.end(JSON.stringify({scope,origin,run,source:bytes.toString('base64'),key:key.toString('base64')}));
  });
}
