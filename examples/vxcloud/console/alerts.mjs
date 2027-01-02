// Instantiate per authorized environment and discard on logout or navigation.
export function alertChanges() {
  let previous=new Map();
  return alerts=>{
    const current=new Map(alerts.map(a=>[a.code,a.level]));
    const events=[];
    for(const [code,level] of current){
      if(previous.get(code)!==level)events.push({code,level});
    }
    for(const code of previous.keys()){
      if(!current.has(code))events.push({code,level:'resolved'});
    }
    previous=current;
    return events;
  };
}
