const bridge = require('../../gray-wx')
const {origin} = require('../../gray-config')
const client = require('../../services/vhttpd-client').createClient({baseURL:origin})

Page({
  data: {code:'', busy:false, error:''},
  onLoad() {
    if (client.hasSession()) this.submit()
  },
  input(e) {
    this.setData({code:e.detail.value, error:''})
  },
  async submit() {
    if (this.data.busy) return
    const code = this.data.code
    if (!client.hasSession() && !/^\d{8}$/.test(code)) {
      this.setData({error:'请输入 8 位数字配对码'})
      return
    }
    this.setData({busy:true, error:''})
    try {
      if (!client.hasSession()) {
        bridge.stageCode(code)
        await client.login()
      }
      const app = getApp()
      await app.initializeWechatIdentity(app.globalData.openidReady)
      wx.switchTab({
        url:'/pages/index/index',
        fail:()=>this.setData({busy:false, error:'进入首页失败，请重试'})
      })
    } catch (e) {
      this.setData({busy:false, error:e.status===401
        ? '配对码有误或已使用，请核对后重试'
        : '连接失败，请检查同一 Wi-Fi、局域网权限和微信调试模式，再重试'})
    }
  }
})
