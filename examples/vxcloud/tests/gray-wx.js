// Installed in the generated miniprogram only. No WeChat login code or developer token.
const {origin, name, env, run} = require('./gray-config.js')
const prefix = 'vxgray:' + env + ':' + run + ':'
function check() {
  if (wx.getAccountInfoSync().miniProgram.envVersion !== 'develop') throw Error('DEV_ONLY')
}
check()
function keys() {
  return wx.getStorageInfoSync().keys.filter(k => k.startsWith(prefix)).map(k => k.slice(prefix.length))
}
let prompt, pendingCode
module.exports = {
  getStorageInfoSync: () => ({keys:keys()}),
  getStorageSync: key => wx.getStorageSync(prefix + key),
  setStorageSync: (key, value) => wx.setStorageSync(prefix + key, value),
  removeStorageSync: key => wx.removeStorageSync(prefix + key),
  clearStorage(options) {
    try {
      keys().forEach(k => wx.removeStorageSync(prefix + k))
      options.success?.({})
    } catch (e) { options.fail?.(e) }
    finally { options.complete?.({}) }
  },
  stageCode(code) { pendingCode = code },
  login(options) {
    check()
    if (name === 'bodytest') {
      const code = pendingCode
      pendingCode = undefined
      if (!code) return options.fail(Error('PAIR_REQUIRED'))
      return options.success({code})
    }
    if (!prompt) prompt = new Promise((resolve, reject) => wx.showModal({
      title: name + ' 开发环境',
      editable: true, placeholderText: '输入本机 8 位配对码',
      success: r => r.confirm && r.content ? resolve({code:r.content.trim()}) : reject(Error('PAIR_CANCELLED')),
      fail:reject
    })).finally(() => { prompt = null })
    prompt.then(options.success, options.fail)
  },
  request(options) {
    check()
    if (!options.url.startsWith(origin + '/')) throw Error('INVALID_GRAY_URL')
    return wx.request({...options, header:{...options.header, 'x-gray-platform':wx.getSystemInfoSync().platform}})
  },
  requestSubscribeMessage(options) {
    const error = {errMsg:'requestSubscribeMessage:fail gray'}
    if (!options.fail) return Promise.reject(error)
    options.fail(error)
    options.complete?.(error)
  }
}
