import assert from 'node:assert/strict';
import {createRequire} from 'node:module';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {build} from './gray-build.mjs';

const root=fs.mkdtempSync(path.join(os.tmpdir(),'vx-place-'));
try{
  build(root,{name:'meetup',origin:'http://127.0.0.1:21352',env:'test',run:'test'});
  const app=root+'/meetup/miniprogram/';
  for(const rel of ['components/business/meeting-map/meeting-map.wxml',
    'components/location-explorer/location-explorer.wxml','pages/meeting/track/track.wxml',
    'pages/meeting/plan/plan.wxml']){
    assert.doesNotMatch(fs.readFileSync(app+rel,'utf8'),/\b(?:subkey|layer-style)\s*=/i);
  }
  assert.doesNotMatch(fs.readFileSync(app+'core/api/map/TencentMapRequestor.ts','utf8'),/wx\.request|gray-disabled/);
  assert.doesNotMatch(fs.readFileSync(app+'core/api/map/TencentMapClient.ts','utf8'),/apis\.map\.qq\.com/);
  const file=app+'pages/meeting/create/create.ts';
  const load=createRequire(file);
  const ts=load(os.homedir()+'/WeChatProjects/miniprogram-meetup/miniprogram/node_modules/typescript');
  const compile=source=>ts.transpileModule(fs.readFileSync(source,'utf8'),{
    compilerOptions:{target:ts.ScriptTarget.ES2020,module:ts.ModuleKind.CommonJS}
  }).outputText;
  const Location=load(app+'shared/domain/Location');
  const Meeting=load(app+'shared/domain/Meeting');
  let page,notice,draft;
  const wx={showToast:o=>{notice=o.title},showLoading(){},hideLoading(){},showModal(){}};
  const loadPage=id=>{
    if(id.endsWith('/Location'))return Location;
    if(id.endsWith('user-auth'))return {};
    if(id.endsWith('window-layout'))return {getWideSheetLayout:()=>null};
    if(id.endsWith('CreateDirectMeetingUseCase'))return {createDirectMeetingUseCase:{execute:async data=>{
      draft=data;
      return {success:false,msg:'no network in test'};
    }}};
    return load(id);
  };
  const places=load('../../../gray-places');
  globalThis.wx=wx;
  new Function('exports','require','Page','wx',compile(file))({},loadPage,options=>{
    page={...options,setData(data){Object.assign(this.data,data)}};
  },wx);
  page.onLoad();
  wx.chooseLocation=({fail})=>fail({errMsg:'chooseLocation:fail cancel'});
  page.onChooseLocation();
  assert.equal(notice,undefined);
  assert.equal(page.data.location,null);
  wx.chooseLocation=({fail})=>fail({errMsg:'auth deny'});
  page.onChooseLocation();
  assert.match(notice,/测试地点/);
  page.onSampleLocation();
  assert.equal(page.data.location.name,'测试咖啡馆');
  assert.equal(page.data.isPageScrollable,true);
  await page.handleSubmit();
  assert.equal(draft.location.name,'测试咖啡馆');
  assert.equal(new Meeting({meeting_time:draft.meetingTime,location:draft.location,is_vote_mode:false}).validateCreate(),null);
  wx.chooseLocation=({success})=>success({name:'新地点',address:'测试',latitude:31.2,longitude:121.5});
  page.onChooseLocation();
  assert.equal(page.data.location.name,'新地点');
  assert.equal(places.places('公园').length,1);
  console.log('PASS native selection, cancel, denial, sample, meeting validation');
}finally{
  delete globalThis.wx;
  fs.rmSync(root,{recursive:true,force:true});
}
