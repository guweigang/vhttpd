// VJSX adapter for vhttpd's PG host. Bind the physical table on the server.
// PollyDB's relation functions require literals, not PG parameter expressions.
export function pollyRows(db, table, columns, parent) {
  for(const name of [table,parent,...columns])
    if(typeof name!=="string" || !/^[a-z_][a-z_0-9]*$/.test(name)) throw Error("Invalid SQL identifier")
  async function query(sql){
    const {rows}=await db.query(sql,[])
    return rows.map(row=>Object.fromEntries(Object.entries(row).map(([k,v])=>[k.toLowerCase(),v])))
  }
  function ref(id,cid){
    if(typeof id!=="string" || !/^[a-zA-Z0-9_-]{1,128}$/.test(id) ||
       typeof cid!=="string" || !/^[a-f0-9]{64}$/.test(cid)) throw Error("Invalid row reference")
    return "REF("+table+",'"+id+"','"+cid+"')"
  }
  return {
    async head(){
      const [head]=await query("SELECT commit_cid FROM POLLY_LOG('main',1)")
      return head.commit_cid
    },
    async at(id,cid){
      const [row]=await query("SELECT "+columns.join(",")+" FROM DEREF("+ref(id,cid)+")")
      return row
    },
    history(id,cid){
      return query("SELECT operation,commit_cid,committed_at FROM POLLY_HISTORY("+ref(id,cid)+",100)")
    },
    descendants(id,cid){
      ref(id,cid)
      return query("SELECT node_id,depth FROM POLLY_DESCENDANTS('"+table+"','"+parent+"','"+id+"','"+cid+"',64)")
    }
  }
}
