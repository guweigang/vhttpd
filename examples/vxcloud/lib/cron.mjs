// Numeric five-field cron. Evaluate in a fixed UTC offset, independent of host TZ.
import {VxCloudError} from './config.mjs';

function invalid(){throw new VxCloudError('INVALID_CRON',400)}
function field(text,min,max,sunday=false){
  const values=new Set();
  for(const part of text.split(',')){
    const match=/^(\*|\d{1,2})(?:-(\d{1,2}))?(?:\/(\d{1,2}))?$/.exec(part);
    if(!match)invalid();
    const [,start,stop,stride]=match;
    if(start==='*'&&stop || start!=='*'&&!stop&&stride)invalid();
    const first=start==='*'?min:Number(start);
    const last=start==='*'?max:Number(stop??start);
    const step=Number(stride??1);
    if(first<min||last>max||last<first||!step||step>max-min+1)invalid();
    for(let i=first;i<=last;i+=step)values.add(sunday&&i===7?0:i);
  }
  return [...values].sort((a,b)=>a-b);
}

export function nextCron(expression,offsetMinutes,after){
  if(typeof expression!=='string'||expression.length>128||!Number.isInteger(offsetMinutes)
      ||offsetMinutes < -720||offsetMinutes>840||!Number.isFinite(after))invalid();
  const parts=expression.trim().split(/\s+/);
  if(parts.length!==5)invalid();
  const mins=field(parts[0],0,59),hours=field(parts[1],0,23);
  const days=field(parts[2],1,31),months=field(parts[3],1,12),week=field(parts[4],0,7,true);
  const bothRestricted=!parts[2].startsWith('*')&&!parts[4].startsWith('*');
  const local=after+offsetMinutes*60000;
  const midnight=Math.floor(local/86400000)*86400000;
  // Skip days, not individual minutes. Include the eight-year leap-day gap across 2100.
  for(let day=midnight;day<=midnight+366*8*86400000;day+=86400000){
    const d=new Date(day);
    if(!months.includes(d.getUTCMonth()+1))continue;
    const dom=days.includes(d.getUTCDate()),dow=week.includes(d.getUTCDay());
    if(!(bothRestricted?dom||dow:dom&&dow))continue;
    for(const hour of hours){
      const start=day+hour*3600000;
      if(start+3600000<=local)continue;
      for(const m of mins){
        const time=start+m*60000;
        if(time>local)return time-offsetMinutes*60000;
      }
    }
  }
  invalid();
}
