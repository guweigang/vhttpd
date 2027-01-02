import fs from 'node:fs';
import path from 'node:path';
import {execFile} from 'node:child_process';
import {promisify} from 'node:util';
import {nonce} from './preview-session.mjs';

// This function is serialized into the isolated developer build. Only public
// routing data is embedded. The SDK keeps its normal wx.login flow.
function install(sdk,{origin,env,run}){
  const init=sdk.init;
  if(wx.getAccountInfoSync().miniProgram.envVersion!=='develop')throw Error('DEV_ONLY');
  const prefix='vxpreview:'+env+':'+run+':';
  let code;
  const wxApi={
    getStorageSync:k=>wx.getStorageSync(prefix+k),
    setStorageSync:(k,v)=>wx.setStorageSync(prefix+k,v),
    removeStorageSync:k=>wx.removeStorageSync(prefix+k),
    getFileSystemManager:()=>wx.getFileSystemManager(),
    downloadFile:options=>wx.downloadFile(options),
    login(options){
      wx.showModal({title:'微信云 · 开发环境',editable:true,placeholderText:'输入本机 8 位配对码',
        success:r=>{
          if(!r.confirm||!/^\d{8}$/.test(r.content?.trim()))return options.fail(Error('PAIR_REQUIRED'));
          code=r.content.trim();
          wx.login(options);
        },fail:options.fail});
    },
    request(options){
      const base='https://preview.invalid/v1/'+env;
      if(!options.url.startsWith(base+'/'))throw Error('PREVIEW_SCOPE');
      const route=options.url.slice(base.length);
      const header={...options.header,'x-gray-platform':wx.getSystemInfoSync().platform};
      if(route==='/auth/login'){header['x-preview-code']=code;code=undefined}
      return wx.request({...options,url:origin+route,header});
    }
  };
  sdk.init=(options={})=>init({...options,env,endpoint:'https://preview.invalid',wxApi});
}

export function copyProject(root,dir,env,origin,run){
  root=fs.realpathSync(root);
  const cfg=JSON.parse(fs.readFileSync(path.join(root,'project.config.json'),'utf8'));
  const src=path.resolve(root,cfg.miniprogramRoot||'.');
  if(cfg.appid!==env.wx_app_id||!/^wx[a-f0-9]{16}$/i.test(cfg.appid))throw Error('项目 AppID 与开发环境不匹配');
  if(!path.relative(root,src)||path.relative(root,src).startsWith('..')||fs.realpathSync(src)!==src)
    throw Error('请将 miniprogramRoot 设为独立的小程序源码子目录');
  const app=path.join(dir,'miniprogram');
  if(!fs.existsSync(path.join(src,'app.json')))throw Error('缺少 app.json');
  const target='miniprogram_npm/@vman/vxcloud/index.js';
  if(!fs.existsSync(path.join(src,target)))throw Error('请先在小程序中安装 @vman/vxcloud 并构建 npm');
  fs.mkdirSync(dir);
  fs.cpSync(src,app,{recursive:true,filter:f=>{
    const name=path.basename(f);
    if(fs.lstatSync(f).isSymbolicLink())throw Error('小程序源码不允许符号链接');
    return !/^(?:\.|node_modules$|cloudfunctions$|project\..*config\.json$)|\.(?:key|pem|p12|sql|map)$/i.test(name);
  }});
  fs.writeFileSync(path.join(dir,'project.config.json'),JSON.stringify({
    appid:cfg.appid,projectname:'vx-preview',compileType:'miniprogram',miniprogramRoot:'miniprogram/',
    libVersion:cfg.libVersion,packOptions:cfg.packOptions,setting:{...cfg.setting,urlCheck:false,uploadWithSourceMap:false}
  }));
  fs.appendFileSync(path.join(app,target),'\n;('+install.toString()+')(module.exports,'+
    JSON.stringify({origin,env:env.env_id,run})+');\n');
}

export function generator(folder,prepare,execute=promisify(execFile),clientName="VXCloud"){
  let pending;
  return async action=>{
    if(action==='generate'){
      const work=path.join(folder,nonce());
      fs.mkdirSync(work,{mode:0o700});
      pending={qr:path.join(work,'preview.jpg'),dir:await prepare(work)};
    }
    const args=action==='confirm'?['polling_task_result','--task-id',pending.id]:
      ['create_preview_qrcode','--project',pending.dir,'--qr-format','image','--qr-output',pending.qr];
    const {VXCLOUD_TOKEN,VXCLOUD_MASTER_KEY,VXCLOUD_DEV_BROKER,...env}=process.env;
    const {stdout}=await execute('wechatide',['-c',clientName,...args],{env,timeout:180000,maxBuffer:8388608});
    // The IDE sometimes truncates per-file statistics even after writing the
    // image. Only accept a complete image from this invocation's private directory.
    let reply;
    try{reply=JSON.parse(stdout.slice(stdout.indexOf('{')))}
    catch{
      if(!fs.existsSync(pending.qr))throw Error('INVALID_IDE_REPLY');
      reply={};
    }
    const result=reply.result||reply;
    const id=result.taskId||reply.taskId||pending.id;
    if((result.pending||reply.pending||result.status==='pending')&&id){pending.id=id;return {pending:true,taskId:id}}
    if(reply.ok===false||result.success===false||!fs.lstatSync(pending.qr).isFile()||fs.statSync(pending.qr).size>512000)throw Error('PREVIEW_FAILED');
    const data=fs.readFileSync(pending.qr);
    const image=previewImage(data);
    fs.rmSync(path.dirname(pending.qr),{recursive:true,force:true});
    pending=null;
    return {image};
  };
}

export function previewImage(data){
    if(data.length>512000)throw Error('INVALID_IMAGE');
    const mime=data.length>=4&&data.readUInt16BE(0)===0xffd8&&data.readUInt16BE(data.length-2)===0xffd9?'jpeg':
      data.length>=20&&data.subarray(0,8).toString('hex')==='89504e470d0a1a0a'&&data.subarray(-8,-4).toString()==='IEND'?'png':null;
    if(!mime)throw Error('INVALID_IMAGE');
    return 'data:image/'+mime+';base64,'+data.toString('base64');
}
