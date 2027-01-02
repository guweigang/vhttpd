// Exercise the generated client modules against the local bridge, without calling WeChat.
import {createRequire} from 'node:module';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';

export async function exercise(root,client){
  const {name,origin}=client;
  const app=root+'/'+name+'/miniprogram/';
  const load=createRequire(app+'app.js');
  const data=new Map([['account','untouched']]);
  let version='release';
  globalThis.wx={
    getAccountInfoSync:()=>({miniProgram:{envVersion:version}}),
    getSystemInfoSync:()=>({platform:'probe'}),
    getStorageSync:k=>data.get(k),
    setStorageSync:(k,v)=>data.set(k,v),
    getStorageInfoSync:()=>({keys:[...data.keys()]}),
    removeStorageSync:k=>data.delete(k),
    showModal:options=>options.success({confirm:true,content:client.code}),
    async request(options){
      try{
        assert(options.url.startsWith(origin+'/'));
        const r=await fetch(options.url,{method:'POST',headers:options.header,body:JSON.stringify(options.data),redirect:'error'});
        options.success({statusCode:r.status,data:await r.json()});
      }catch(e){options.fail(e)}
    }
  };
  try{
    assert.throws(()=>load('./gray-wx'),/DEV_ONLY/);
    version='develop';
    const adapter=load('./gray-wx');
    assert.throws(()=>adapter.request({url:'https://invalid.example/'}),/INVALID_GRAY_URL/);
    assert.equal(adapter.getStorageSync('account'),undefined);
    adapter.setStorageSync('account','test');
    let result;
    if(name==='bodytest'){
      const {createClient}=load('./services/vhttpd-client');
      assert.throws(()=>createClient({baseURL:'https://invalid.example'}));
      const sdk=createClient({baseURL:origin});
      let page, entered=false;
      globalThis.Page=options=>{page={...options,setData:changes=>Object.assign(options.data,changes)}};
      globalThis.getApp=()=>({globalData:{},initializeWechatIdentity:async()=>assert(sdk.hasSession())});
      wx.switchTab=({url})=>{assert.equal(url,'/pages/index/index');entered=true};
      wx.showModal=()=>assert.fail('Unexpected modal');
      load('./pages/gray-pair/index');
      page.onLoad();
      assert(!entered&&!page.data.busy);
      page.input({detail:{value:'00000000'}});
      await page.submit();
      assert(!entered&&!page.data.busy&&page.data.error);
      page.input({detail:{value:client.code}});
      await Promise.all([page.submit(),page.submit()]);
      assert(entered);
      result=(await sdk.callFunction({name:'getOpenId'})).result;
    }else{
      const ts=load(os.homedir()+'/WeChatProjects/miniprogram-meetup/miniprogram/node_modules/typescript');
      const file=app+'core/infrastructure/MeetupVhttpd.ts';
      const js=ts.transpileModule(fs.readFileSync(file,'utf8'),{
        compilerOptions:{target:ts.ScriptTarget.ES2020,module:ts.ModuleKind.CommonJS}
      }).outputText;
      const sdk={};
      new Function('exports','require',js)(sdk,createRequire(file));
      assert.throws(()=>sdk.configureMeetupVhttpd('https://invalid.example'),/INVALID_VHTTPD_ENDPOINT/);
      sdk.configureMeetupEndpointForLaunch({publicOrigin:origin,devtoolsOrigin:origin});
      result=await sdk.callMeetupVhttpd('user',{$url:'getOpenId'});
    }
    assert.equal(result.openid,'local_'+name+'_host');
    adapter.clearStorage({});
    assert.deepEqual([...data],[['account','untouched']]);
    version='trial';
    assert.throws(()=>adapter.request({url:origin+'/auth/login'}),/DEV_ONLY/);
    console.log('CLIENT PASS',name);
  }finally{delete globalThis.Page;delete globalThis.getApp;delete globalThis.wx}
}
