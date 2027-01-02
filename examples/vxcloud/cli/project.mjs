import fs from 'node:fs';
import path from 'node:path';
import {analyze} from './analyze.mjs';

const entry=/^[a-zA-Z][\w-]{0,63}$/;
const source=/\.(js|cjs|json)$/;
const excluded=name=>name.startsWith('.') || ['node_modules','miniprogram_npm','package-lock.json'].includes(name);
function stat(root,relative) {
  let full=root, info;
  for (const segment of relative.split('/')) {
    if (!segment || segment==='..' || excluded(segment) || segment.includes('\\')) throw Error('非法路径 '+relative);
    full=path.join(full,segment);
    try { info=fs.lstatSync(full); }
    catch (err) { if (err.code==='ENOENT' || err.code==='ENOTDIR') return; throw err; }
    if (info.isSymbolicLink()) throw Error('禁止符号链接 '+relative);
  }
  return info;
}
function members(root,relative) {
  return stat(root,relative)?.isDirectory() ? fs.readdirSync(path.join(root,relative)).filter(n=>!excluded(n)).sort() : [];
}
export function locate(root,selected) {
  const candidates=['','server/vhttpd/app','server',...members(root,'server/apps').map(name=>'server/apps/'+name)];
  const valid=candidates.filter(dir=>{
    const base=dir?dir+'/cloudfunctions':'cloudfunctions';
    return members(root,base).some(name=>entry.test(name) && stat(root,base+'/'+name+'/index.js')?.isFile());
  });
  if (selected) {
    if (!valid.includes(selected==='.'?'':selected)) throw Error('无效的 --app，可选目录 '+valid.join(', '));
    return selected==='.'?'':selected;
  }
  if (!valid.length) throw Error('找不到 cloudfunctions/<name>/index.js，请指定已编译的应用目录');
  if (valid.length>1) throw Error('发现多个应用，请用 --app 指定其中一个目录 '+valid.map(x=>x||'.').join(', '));
  return valid[0];
}

export function inspect(root,selected,{client=true}={}) {
  const dir=locate(root,selected), app=path.resolve(root,dir);
  const files=[],seen=new Set();
  const report={appRoot:dir||'.',functions:[],bytes:0,paths:[],issues:[],apis:{},variables:new Set(),routes:false,shared:[]};
  function collect(relative) {
    if (seen.has(relative)) return;
    seen.add(relative);
    const info=stat(app,relative);
    if (info?.isDirectory()) {
      for (const name of members(app,relative)) collect(relative+'/'+name);
      return;
    }
    if (!info?.isFile() || !(source.test(relative) || /-LICENSE\.txt$/.test(relative))) {
      report.issues.push({path:relative,reason:'仅打包代码、JSON 和依赖许可',level:'review'});
      return;
    }
    report.bytes+=info.size;
    if (report.bytes>16*1024*1024 || files.length>=512) throw Error('超过 16 MiB 或 512 个文件');
    const bytes=fs.readFileSync(path.join(app,relative));
    files.push({path:relative,data_base64:bytes.toString('base64')});
    if (!relative.startsWith('cloudfunctions/')) report.shared.push(relative);
    if (!/\.(js|cjs)$/.test(relative)) return;
    analyze(bytes.toString(),relative,report,(id,line)=>{
      const base=path.posix.join(path.posix.dirname(relative),id);
      if (/^(cloudfunctions|shared|lib\/dependencies)\//.test(base) && !base.includes('\\')) {
        const target=[base,base+'.js',base+'.cjs',base+'.json',base+'/index.js']
          .find(file=>source.test(file) && stat(app,file)?.isFile());
        if (target) {
          collect(target);
          const license=target.replace(/\.(js|cjs)$/,'-LICENSE.txt');
          if (license!==target && stat(app,license)?.isFile()) collect(license);
          return;
        }
      }
      report.issues.push({path:relative,line,reason:'未找到或超出可打包范围 '+id,level:'blocker'});
    });
  }
  for (const name of members(app,'cloudfunctions')) {
    const base='cloudfunctions/'+name;
    if (!stat(app,base)?.isDirectory()) continue;
    if (!entry.test(name) || !stat(app,base+'/index.js')?.isFile()) throw Error(base+'/index.js 缺失或函数名称无效');
    report.functions.push(name);
    collect(base);
  }
  files.sort((a,b)=>a.path.localeCompare(b.path));
  report.paths=files.map(file=>file.path);
  report.variables=[...report.variables].sort();
  if (client) report.client=inspectClient(root,app,report.issues);
  if (stat(app,'component.toml')?.isFile()) {
    report.issues.push({path:'component.toml',level:'review',reason:'仅迁移函数，独立应用的 HTTP 路由、触发器和资源绑定需单独核对'});
  }
  report.blockers=report.issues.filter(item=>item.level==='blocker').length;
  return {files,report};
}

// Client sources are read for integration hints only. Never include them in a release.
function inspectClient(root,app,issues) {
  const client={adapters:[],realtime:[],cloud:[]};
  if (!stat(root,'project.config.json')?.isFile()) return client;
  const config=JSON.parse(fs.readFileSync(path.join(root,'project.config.json'),'utf8'));
  // The vhttpd component is outside the function bundle. Detect both the
  // ticket endpoint and the publisher before suggesting reuse.
  const reads=(file,pattern)=>{
    const info=stat(app,file);
    return info?.isFile() && info.size<=1048576 && pattern.test(fs.readFileSync(path.join(app,file),'utf8'));
  };
  client.wsHub=Boolean(reads('app.mjs',/['"]\/realtime\/ticket['"]/) &&
    reads('lib/realtime.mjs',/\.websocketDispatch\s*\(/));
  const base=(config.miniprogramRoot || 'miniprogram').replace(/^\.\//,'').replace(/\/+$/,'');
  let budget=32*1024*1024;
  function visit(dir) {
    for (const name of members(root,dir)) {
      const relative=dir+'/'+name;
      const info=stat(root,relative);
      if (info.isDirectory()) { visit(relative); continue; }
      if (!info.isFile() || !/\.(js|ts)$/.test(name) || name.endsWith('.d.ts')) continue;
      budget-=info.size;
      if (budget<0) throw Error('小程序源码超过 32 MiB 扫描上限');
      const text=fs.readFileSync(path.join(root,relative),'utf8');
      if (text.includes('/auth/login') && text.includes('/functions/')) client.adapters.push(relative);
      if (text.includes('/realtime') && text.includes('connectSocket')) {
        client.realtime.push(relative);
        issues.push(client.wsHub
          ? {path:relative,level:'review',reason:'已有 vhttpd WS Hub，保留票据和订阅路由，核对迁移后的变更广播'}
          : {path:relative,level:'blocker',reason:'需要单独适配实时订阅和票据接口'});
      }
      if (/^(?!\s*\/\/).*\bwx\.cloud\./m.test(text)) client.cloud.push(relative);
    }
  }
  if (base && base!=='.') visit(base);
  return client;
}

export function migrate(root,selected,out) {
  const {files,report}=inspect(root,selected);
  const plan={...report,mode:out?'copy':'preview'};
  if (!out) return plan;
  const target=path.resolve(out);
  const parent=fs.realpathSync(path.dirname(target));
  const dest=path.join(parent,path.basename(target));
  const relative=path.relative(fs.realpathSync(root),dest);
  if (!relative.startsWith('..'+path.sep) && relative!=='..') throw Error('输出目录必须位于源项目之外');
  fs.mkdirSync(dest,{mode:0o700});
  try {
    for (const file of files) {
      const filename=path.join(dest,file.path);
      fs.mkdirSync(path.dirname(filename),{recursive:true,mode:0o700});
      fs.writeFileSync(filename,file.data_base64,{encoding:'base64',flag:'wx',mode:0o600});
    }
    const check=inspect(dest);
    if (JSON.stringify(check.files)!==JSON.stringify(files)) throw Error('迁移副本校验失败');
    fs.writeFileSync(path.join(dest,'migration-report.json'),JSON.stringify(plan,null,2)+'\n',{mode:0o600,flag:'wx'});
  } catch (error) {
    fs.rmSync(dest,{recursive:true,force:true});
    throw error;
  }
  return plan;
}
