// Embedded in standalone product pages. The server alone decides when to challenge.
// A rejected write is retried once, never on a transport failure.
async function verifyProduct(client){
 const grant=await vmanSSO('stepup')
 if(grant)return grant
 const dialog=document.createElement('dialog')
 dialog.className='vm-panel vm-verify'
 dialog.setAttribute('aria-labelledby','stepTitle')
 dialog.innerHTML='<h2 id="stepTitle">验证身份</h2><p class="vm-note" role="status">请使用已绑定的 VMan 账号验证。完成后将继续刚才的操作，当前页面和填写的内容会保留。</p><div class="vm-stack"><button type="button" class="primary">使用 VMan 验证</button><button type="button">取消</button></div>'
 document.body.append(dialog)
 const controller=new AbortController()
 const flow={signal:controller.signal}
 try{
  return await new Promise((resolve,reject)=>{
   const [start,cancel]=dialog.querySelectorAll('button')
   const note=dialog.querySelector('p'),title=dialog.querySelector('h2')
   function stop(){
    controller.abort()
    reject(Error('已取消验证，操作未执行。'))
   }
   dialog.oncancel=e=>{e.preventDefault();stop()}
   cancel.onclick=stop
   start.onclick=async()=>{
    if(flow.popup&&!flow.popup.closed){
     flow.popup.focus()
     return
    }
    if(flow.popup)return
    try{
     const result=vmanWindow(client,'stepup',flow)
     if(flow.popup){
      title.textContent='请在 VMan 窗口验证'
      note.textContent='验证完成后会自动返回并继续操作。若找不到验证窗口，请点击下方按钮。'
      start.textContent='返回验证窗口'
     }
     resolve(await result)
    }catch(e){
     if(controller.signal.aborted)return
     flow.popup=null
     title.textContent='验证未完成'
     note.textContent=e.message
     start.textContent='重新打开验证窗口'
     start.focus()
    }
   }
   dialog.showModal()
  })
 }finally{dialog.close();dialog.remove()}
}

async function vmanWindow(client,mode,flow={}){
 const auth='https://auth.vman.pub'
 const popup=window.open('about:blank','_blank','popup,width=1024,height=800')
 if(!popup)throw Error('浏览器拦截了验证窗口。请允许此网站弹出窗口后重试。')
 flow.popup=popup
 const encode=bytes=>Array.from(new Uint8Array(bytes),b=>b.toString(16).padStart(2,'0')).join('')
 try{
  const verifier=encode(crypto.getRandomValues(new Uint8Array(32)))
  const challenge=encode(await crypto.subtle.digest('SHA-256',new TextEncoder().encode(verifier)))
  flow.signal?.throwIfAborted()
  return await new Promise((resolve,reject)=>{
   const end=Date.now()+600000
   function cleanup(){
    clearInterval(timer)
    flow.signal?.removeEventListener('abort',abort)
    window.removeEventListener('message',received)
   }
   function abort(){
    cleanup();reject(Error('已取消验证。'))
   }
   function received(e){
    if(e.origin!==auth||e.source!==popup||e.data?.challenge!==challenge||!/^[a-f0-9]{64}$/.test(e.data.code))return
    cleanup();resolve({mode,code:e.data.code,verifier})
   }
   const timer=setInterval(()=>{
    if(popup.closed||Date.now()>end){
     cleanup();reject(Error('窗口已关闭或验证已超时。可以重新打开窗口继续。'))
    }
   },500)
   flow.signal?.addEventListener('abort',abort)
   window.addEventListener('message',received)
   try{
    popup.location=auth+'/#'+new URLSearchParams({client,challenge,mode})
    popup.focus()
   }catch(e){cleanup();reject(e)}
  })
 }finally{if(!popup.closed)popup.close()}
}
