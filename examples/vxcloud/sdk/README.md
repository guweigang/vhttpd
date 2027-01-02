# @vman/vxcloud 0.6.0

微信小程序 CommonJS 客户端，附 TypeScript 声明，无运行时依赖。发布前在本地对 sdk 目录执行 npm pack，把 tgz 安装到小程序项目，使用开发者工具构建 npm。也可以直接复制 index.js 和 client.js 到同一目录，按相对路径引入。

```js
const cloud = require('@vman/vxcloud')
const dev = cloud.init({env: 'env_example', endpoint: 'https://cloud.vman.pub'})
dev.callFunction({name: 'hello', data: {from: 'phone'}})
  .then(({result, requestId}) => console.log(requestId, result))
  .catch(error => console.warn(error.requestId, error.errMsg))
```

控制台「SDK 与联调」可复制实际配置。endpoint 填服务源地址，默认 https://cloud.vman.pub，自动附加 /v1/环境ID。HTTP 仅支持带端口的 127.0.0.1，用于本机测试。先填写该环境的微信凭据，在小程序配置请求和下载合法域名。小程序不需要 PAT 或 AppSecret。

init 返回独立实例，模块级方法指向最近初始化的实例。首次请求和本地会话过期时自动调用 wx.login，同一实例并发登录会合并。401 清理对应缓存，业务请求不会自动重发。login 可主动登录，clearSession 只清本地缓存。

支持 callFunction、uploadFile、downloadFile、getTempFileURL、deleteFile 的 Promise 与 success、fail、complete。参数见 index.d.ts。上传默认上限 10 MiB，服务端限制同样生效。数据库操作在云函数中使用 wx-server-sdk。迁移时替换所用的 wx.cloud 引用，不要覆盖全局对象。
