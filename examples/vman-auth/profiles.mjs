// Public profile data only. Credentials and account ownership live in managedAccess.
// VMan runs a single synchronous writer lane. Reserve a handle before publishing it.
import fs from 'node:fs'
import crypto from 'node:crypto'
const hash=s=>crypto.createHash('sha256').update(s).digest('hex')
function directory(id){
  const root=process.env.VHTTPD_WORKSPACE_DIR
  if(!root?.startsWith('/')||!/^[0-9a-f]{24}$/.test(id))throw Error('profile_unavailable')
  return root+'/profiles'
}
export function profile(id){
  const file=directory(id)+'/'+id+'.json'
  return fs.existsSync(file)?JSON.parse(fs.readFileSync(file,'utf8')):{username:'',nickname:''}
}
export function saveProfile(id,fields){
  const dir=directory(id)
  const prior=profile(id)
  const username=String(fields.username??'').trim().toLowerCase()
  const nickname=String(fields.nickname??'').trim()
  if(username&&!/^[a-z][a-z0-9_-]{2,29}$/.test(username)||[...nickname].length>40||/[\x00-\x1f\x7f]/.test(nickname))throw Error('invalid_profile')
  if(prior.username&&username!==prior.username)throw Error('username_fixed')
  fs.mkdirSync(dir,{recursive:true,mode:0o700})
  if(username){
  const owner=dir+'/handle-'+hash(username)
  if(!fs.existsSync(owner))fs.writeFileSync(owner,id,{flag:'wx',mode:0o600})
  if(fs.readFileSync(owner,'utf8')!==id)throw Error('username_taken')
  }
  const temp=dir+'/'+id+'.tmp'
  fs.writeFileSync(temp,JSON.stringify({username,nickname}),{mode:0o600})
  fs.renameSync(temp,dir+'/'+id+'.json')
  return {username,nickname}
}
