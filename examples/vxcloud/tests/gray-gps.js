// Dual preview uses synthetic coordinates even when the phone has GPS permission.
const bridge = require('./gray-wx')
const {origin} = require('./gray-config')
let timer
function point() {
  const slot = bridge.getStorageSync('wcf-session:' + origin)?.slot
  const step = Math.floor(Date.now() / 10000) % 4
  const offset = slot === 'B' ? 0.003 : -0.003
  return {latitude:31.245+offset, longitude:121.49+step*0.0005, accuracy:10,speed:1.2}
}
function stop(){clearInterval(timer);timer=undefined}
module.exports = {
  getPermissionStatus:async()=> 'authorized',
  getCurrentLocation:async()=>point(),
  start({onUpdate}={}){
    stop()
    timer=setInterval(()=>onUpdate?.(point()),10000)
    onUpdate?.(point())
  },
  stop
}
