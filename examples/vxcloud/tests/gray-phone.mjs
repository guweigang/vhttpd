// Restrict this check to the manually provisioned private meetup. Never print PII.
export async function manualMeeting(m){
  const meetings=Object.values(await m.exported('meetings')).filter(row=>
    row.title==='双机真机验收'&&row._openid==='local_meetup_host'&&row.is_private);
  if(meetings.length!==1)throw Error('Expected a single manual dual-device fixture');
  if(!meetings[0]._id)throw Error('Missing manual meeting id');
  return meetings[0];
}

export async function phoneData({meetup:m}){
  const meeting=await manualMeeting(m), id=meeting._id;
  const related=async collection=>Object.values(await m.exported(collection))
    .filter(row=>row.meeting_id===id||row.meetingId===id||row._id===id);
  const members=await related('attendees');
  const messages=await related('notifications');
  const sessions=await related('tracking_sessions');
  const role=who=>who==='local_meetup_host'?'A':who==='local_meetup_guest'?'B':'other';
  console.log('meeting',meeting.status,'private',meeting.is_private);
  for(const a of members)console.log('member',role(a._openid),a.role,a.status,a.joined_at,a.accepted_at);
  for(const n of messages)console.log('notification',role(n.toUserId),n.type,n.status,n.createdAt);
  console.log('tracking sessions',sessions.length);
  for(const s of sessions)console.log('locations',Object.keys(s.locations||{}).map(role));
}
