import {parse} from 'acorn';
import fs from 'node:fs';
const {methods} = await import(fs.existsSync(new URL('./pack-runtime.mjs',import.meta.url))
  ? '../lib/cloud/openapi.mjs' : './bundled/openapi.mjs');

const dbMethods = new Set(['collection','command','runTransaction','serverDate']);
const cloudMethods = new Set(['init','database','getWXContext','callFunction','getTempFileURL','getProfileAvatarURL','downloadFile','uploadFile','deleteFile','DYNAMIC_CURRENT_ENV']);
const builtins = new Set(['wx-server-sdk','fs','path','crypto']);

function walk(node,visit) {
  if (!node || typeof node.type!=='string') return;
  visit(node);
  for (const child of Object.values(node)) {
    if (Array.isArray(child)) child.forEach(item=>walk(item,visit));
    else if (child?.type) walk(child,visit);
  }
}

function member(node) {
  if (node.type==='Identifier') return node.name;
  if (node.type!=='MemberExpression') return '';
  const name = node.computed ? node.property.value : node.property.name;
  return name ? member(node.object)+'.'+name : '';
}

// Static hints only. Do not evaluate a project's config scripts, modules or dependencies.
export function analyze(source,relative,report,dependency) {
  const issue = (line,reason,level='review')=>report.issues.push({path:relative,line,reason,level});
  const checkArrayUpdate=(line,method)=>{
    if (method==='push') issue(line,'db.command.push 是数组追加，需改为事务内读取并更新数组，或保留自定义实现','blocker');
    else if (['pull','unshift','pop','shift','addToSet'].includes(method)) issue(line,'未支持 db.command.'+method,'blocker');
  };
  let tree;
  try {
    tree=parse(source,{ecmaVersion:'latest',locations:true,allowReturnOutsideFunction:true});
  } catch (error) {
    issue(error.loc.line,'无法按 CommonJS 解析，请先编译','blocker');
    return;
  }
  // A direct feature test with a separate fallback still needs review.
  // Mark only the guarded references, never every use of the same name.
  const guarded = new WeakSet();
  const knownOpenAPI = new WeakSet();
  walk(tree,node=>{
    const line=node.loc.start.line;
    if (node.type==='ConditionalExpression' && node.test.type==='MemberExpression'
        && node.test.object.type==='Identifier' && ['db','tx','transaction'].includes(node.test.object.name)
        && ['CallExpression','ObjectExpression'].includes(node.alternate.type)) {
      const key=member(node.test);
      walk(node.consequent,ref=>{
        if (ref.type==='MemberExpression' && member(ref)===key) {
          guarded.add(node.test);
          guarded.add(ref);
        }
      });
      if (guarded.has(node.test) && !dbMethods.has(key.split('.')[1])) {
        issue(line,'核对可选扩展 '+key+' 的备用实现');
      }
    }
    if (node.type==='CallExpression') {
      const call=member(node.callee);
      if (call==='require') {
        const id=node.arguments[0]?.value;
        if (typeof id!=='string') issue(line,'动态 require，需手动核对');
        else if (id.startsWith('.')) dependency(id,line);
        else if (!builtins.has(id.replace(/^node:/,''))) issue(line,'检查外部依赖 '+id,'blocker');
      }
      if (call.startsWith('cloud.openapi.')) {
        if (methods.includes(call.slice('cloud.openapi.'.length))) {
          knownOpenAPI.add(node.callee.object.object);
          issue(line,'核对微信授权和环境凭据 '+call);
        }
        report.openApi ??= [];
        if (!report.openApi.includes(call)) report.openApi.push(call);
      }
      if (call==='fetch') issue(line,'核对外部 HTTP 服务与网络配置');
      if (/\.(aggregate|field|watch|startTransaction)$/.test(call)) issue(line,'未支持 '+call.split('.').pop(),'blocker');
    }
    if (node.type!=='MemberExpression') return;
    const key=member(node);
    const [obj,method,third]=key.split('.');
    if (key==='cloud.getProfileAvatarURL') issue(line,'核对头像文件所有者和 avatars 路径');
    if (obj==='db' && method==='command' && third) {
      checkArrayUpdate(line,third);
    }
    if (obj==='process' && method==='env' && third && /^[A-Za-z_]\w*$/.test(third)) report.variables.add(third);
    if (obj==='process' && method==='env' && ['WX_APP_ID','WX_APP_SECRET'].includes(third)) {
      issue(line,'核对 '+third+' 的注入方式，微信凭据不会自动导出到函数环境');
    }
    if (!method || third) return;
    if (['cloud','db','tx','transaction'].includes(obj)) {
      const api = obj==='tx'||obj==='transaction'?'db.'+method:key;
      report.apis[api]=(report.apis[api] || 0)+1;
      if (!knownOpenAPI.has(node) && !guarded.has(node) && !(obj==='cloud'?cloudMethods:dbMethods).has(method)) issue(line,'需适配 '+key,'blocker');
    }
    if (['command','_'].includes(obj)) checkArrayUpdate(line,method);
    if (method==='$url') report.routes=true;
  });
}
