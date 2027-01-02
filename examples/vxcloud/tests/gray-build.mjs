import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import assert from 'node:assert/strict';

export function build(root, config) {
  const {name,origin}=config;
  const source=path.join(os.homedir(),'WeChatProjects','miniprogram-'+name);
  const project=JSON.parse(fs.readFileSync(path.join(source,'project.config.json')));
  const dir=path.join(root,name), app=path.join(dir,'miniprogram');
  fs.mkdirSync(dir);
  fs.writeFileSync(path.join(dir,'project.config.json'), JSON.stringify({
    appid:project.appid,projectname:name+'-vxgray',compileType:'miniprogram',
    miniprogramRoot:'miniprogram/',libVersion:project.libVersion,packOptions:project.packOptions,
    setting:{...project.setting,urlCheck:false,uploadWithSourceMap:false}
  },null,2));
  fs.cpSync(path.join(source,'miniprogram'),app,{recursive:true,filter:file=>
    !/^(?:\.|node_modules$)|\.(?:key|pem|p12|sql|map)$/i.test(path.basename(file)) && !fs.lstatSync(file).isSymbolicLink()});
  function edit(rel,pattern,value){
    const file=path.join(app,rel), old=fs.readFileSync(file,'utf8');
    const next=old.replace(pattern,value);
    assert.notEqual(old===next,true,'Unrecognized client: '+rel);
    fs.writeFileSync(file,next);
  }
  const fixed=JSON.stringify(origin);
  if(name==='bodytest'){
    edit('app.ts',/    this\.initializeWechatIdentity\(null\)\.catch[\s\S]*?\n    \}\);/, '    // The development pairing page starts identity initialization.');
    edit('config/env.ts',"'https://bodytest.bullsoft.org'",fixed);
    edit('services/backend-environment.js',"['develop', 'trial', 'release']","['develop']");
    edit('services/vhttpd-client.js',/^  if \(!\/\^https:.*$/m,'  if (base !== '+fixed+') {');
    edit('services/CloudBackend.ts','await backend.client.login();','if (!backend.client.hasSession()) await backend.client.login();');
    edit('services/VirtualPaymentService.ts','(wx as any).requestVirtualPayment','undefined as any');
  }else{
    edit('config/config.ts',"'https://meetup.bullsoft.org'",fixed);
    edit('config/config.ts',"'http://127.0.0.1:60188'",fixed);
    edit('config/config.ts',/key: \[[^\]]+\]/,"key: [] as string[]");
    edit('core/api/map/TencentMapRequestor.ts',/const defaultKeys = \[[^\]]+\];/,"const defaultKeys: string[] = [];");
    // Use the native default map. No custom tiles or Tencent Web API in gray builds.
    for(const rel of ['components/business/meeting-map/meeting-map.wxml',
      'components/location-explorer/location-explorer.wxml',
      'pages/meeting/plan/plan.wxml','pages/meeting/track/track.wxml']){
      edit(rel,/\s+(?:subkey|layer-style)="[^"]*"/g,'');
    }
    edit('core/api/map/TencentMapRequestor.ts',/  async get\(apiPath: string, params: RequestParams = \{\}\) \{[\s\S]*?\n  \}/,
      "  async get(_apiPath: string, _params: RequestParams = {}): Promise<unknown> { return null; }");
    edit('core/api/map/TencentMapClient.ts',/  getStaticMapUrl\(latitude: number, longitude: number\) \{[\s\S]*?\n  \}/,
      "  getStaticMapUrl(_latitude: number, _longitude: number) { return ''; }");
    if(config.dual) edit('components/business/meeting-map/meeting-map.wxml','show-location="{{showLocation}}"','show-location="{{false}}"');
    fs.copyFileSync(new URL('gray-places.js',import.meta.url),path.join(app,'gray-places.js'));
    const create='pages/meeting/create/create';
    edit(create+'.ts',/  onChooseLocation\(\) \{[\s\S]*?\n  \},/,`
  onChooseLocation() { require('../../../gray-places').choose(this); },
  onSampleLocation() { require('../../../gray-places').useSample(this); },`);
    edit(create+'.wxml','点击打开地图挑选心仪餐厅','点击打开微信地图选点');
    edit(create+'.wxml','<view class="section-kicker blue">聚会地点</view>',`<view class="section-kicker blue">聚会地点</view>
        <button size="mini" style="margin:0;color:#08674a" bindtap="onSampleLocation">使用测试地点</button>`);
    edit('domain/service/MapService.ts',/(  async searchSurroundingPOIs\([\s\S]*?\n  \{?\) \{)[\s\S]*?\n  \}\n\n  async getPlaceDetail/,`$1
    const samples = require('../../gray-places').places(keyword);
    return this.decoratePlacesForUI(samples, {latitude:lat, longitude:lng});
  }

  async getPlaceDetail`);
    edit('pages/meeting/plan/plan.wxml','搜索地点或分类','搜索测试地点，如咖啡馆');
    const file='core/infrastructure/MeetupVhttpd.ts';
    if(config.dual){
      fs.copyFileSync(new URL('gray-gps.js',import.meta.url),path.join(app,'gray-gps.js'));
      edit('core/infrastructure/GPSManager.ts',/^[\s\S]+$/, "export = require('../../gray-gps');");
      edit('behaviors/location-behavior.ts',/await wx\.getLocation\(\{[\s\S]*?\}\)/,"await require('../gray-gps').getCurrentLocation()");
      edit(file,'return { token: value.token, expiresAt: value.expiresAt };',
        'return { token: value.token, expiresAt: value.expiresAt, slot: value.slot } as Session;');
      edit('pages/index/index.wxml','<view class="calendar-card">',`<button size="mini" style="margin:16rpx auto;color:#08674a" bindtap="openGrayInvite">双机验收 · 打开邀请（模拟定位）</button>
    <view class="calendar-card">`);
      edit('pages/index/index.ts','Page({',`Page({
  openGrayInvite() {
    const {origin} = require('../../gray-config');
    const session=wx.getStorageSync('wcf-session:'+origin);
    if(!session?.token) return wx.showToast({title:'请先配对',icon:'none'});
    wx.request({url:origin+'/gray/invite',method:'POST',data:{},header:{authorization:'Bearer '+session.token},
      success:(res:any)=>{
        if(!res.data?.id)return wx.showToast({title:'邀请暂不可用',icon:'none'});
        wx.navigateTo({url:'/pages/meeting/apply/apply?id='+encodeURIComponent(res.data.id)});
      },
      fail:()=>wx.showToast({title:'请检查局域网连接',icon:'none'})
    });
  },`);
    }
    edit(file,/!devtools && .*?\.test\(publicOrigin\)/,'publicOrigin !== '+fixed);
    edit(file,/\/\^https:.*?\.test\(base\)/g,'(base === '+fixed+')');
  }
  for(const rel of fs.readdirSync(app,{recursive:true})){
    if(!/\.[jt]s$/.test(rel)||rel.endsWith('.d.ts'))continue;
    const file=path.join(app,rel);
    const module=path.relative(path.dirname(file),path.join(app,'gray-wx')).split(path.sep).join('/') || 'gray-wx';
    const code=fs.readFileSync(file,'utf8').replace(/\b(?:wx|wxApi)\.(getStorageSync|setStorageSync|removeStorageSync|getStorageInfoSync|clearStorage|requestSubscribeMessage|login|request)\b/g,
      (_,method)=>'require("'+(module.startsWith('.')?module:'./'+module)+'").'+method);
    assert(!/bullsoft\.org|\.requestVirtualPayment\s*\(/.test(code),rel);
    fs.writeFileSync(file,code);
  }
  fs.copyFileSync(new URL('gray-wx.js',import.meta.url),path.join(app,'gray-wx.js'));
  fs.writeFileSync(path.join(app,'gray-config.js'),'module.exports = '+JSON.stringify(config));
  const manifest=JSON.parse(fs.readFileSync(path.join(app,'app.json')));
  if(name==='bodytest'){
    fs.cpSync(new URL('gray-pair/',import.meta.url),path.join(app,'pages/gray-pair'),{recursive:true});
    manifest.pages.unshift('pages/gray-pair/index');
    manifest.entryPagePath='pages/gray-pair/index';
  }
  manifest.window={...manifest.window,navigationBarTitleText:name+' · DEV'};
  fs.writeFileSync(path.join(app,'app.json'),JSON.stringify(manifest,null,2));
  console.log(name,config.env,origin,dir);
}
