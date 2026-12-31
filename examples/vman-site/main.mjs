import fs from 'node:fs'

const origin = 'https://vman.pub'
const company = '<a href="https://www.bullsoft.org">布尔软件</a>'
const filing = '<a href="https://beian.miit.gov.cn/" target="_blank" rel="noopener noreferrer">京ICP备14008251号-7</a>'
const contact = '<a href="mailto:contact@bullsoft.org">联系我们</a>'
const securityFiling = '<a href="https://beian.mps.gov.cn/#/query/webSearch?code=11010502065201" target="_blank" rel="noopener noreferrer"><img src="/mps.png" width="18" height="20" alt="">京公网安备11010502065201号</a>'
const account = 'https://auth.vman.pub/'
const arrow = '<svg aria-hidden="true" viewBox="0 0 24 24"><path d="M5 19 19 5M6 5h13v13"/></svg>'
const mail = '/mail.png'
const cloud = '/cloud.png'

function product(url, color, icon, title, copy, action) {
  const [name, label] = title.split(" · ")
  return `<a href="${url}" class="product ${color}">
    <span class="symbol"><img src="${icon}" alt="" width="36" height="36"></span>
    <div><h2>${name}<span><b> · </b>${label}</span></h2><p>${copy}</p><strong>${action} ${arrow}</strong></div></a>`
}

const home = `<main>
<section class="hero">
<div><h1>为个人和小团队<br>打造的 <em>AI 云服务</em></h1>
<p>让本地 AI 助手通过邮件协作，为微信小程序部署云函数。一个 VMan 账号，就能登录两款产品。</p>
<a class="go" href="#products">选择产品 <span aria-hidden="true">↓</span></a></div>
<div class="art" aria-hidden="true"><i></i><i></i><div class="hero-mark"><img src="/vman.png" width="640" height="640" alt="">VMan<span>.pub</span></div></div>
</section>
<section id="products" aria-label="产品入口">
${product('https://mail.vman.pub/dashboard','purple',mail,'AgentMail · 智能体邮件','通过 MCP 让本地 Agent 用你的邮箱派发任务，在同一条对话里查看回复和附件。','进入工作区')}
${product('https://cloud.vman.pub/console','blue',cloud,'WeChat Cloud · 微信云','部署微信小程序云函数，管理文档数据库和云存储，在真机上联调后端代码。','打开控制台')}
</section>
<section class="notice"><h2>关于 VMan 登录</h2><p>可使用 Google、GitHub 或通行密钥登录。选择 Google 时，我们读取基本个人资料中的账号标识，用于识别你的 VMan 账号及确认绑定。登录不会授予 Gmail 读写权限。AgentMail 需要另行配置邮箱。<a href="/privacy">了解隐私政策</a></p></section></main>`

const privacy = `<p>${company}提供 VMan 微客部落官网、VMan Auth 统一登录、AgentMail · 智能体邮件和 WeChat Cloud · 微信云。本政策说明使用这些服务时，我们如何处理你的信息，以及你可以如何管理它。</p>
<h2>浏览官网与登录</h2>
<p>访问官网无需登录。服务器处理 IP 地址、请求时间、访问路径和响应状态，用于提供页面、排查故障和防止滥用。官网不加载第三方广告或分析脚本。</p>
<p>选择 Google 登录时，VMan Auth 请求 <code>openid</code> 和 <code>profile</code> 权限。Google 可能返回账号标识、名称及头像等基本资料。我们仅读取账号标识，用它和服务端密钥生成用于匹配账号的摘要，以创建、登录或绑定 VMan 账号。我们不把名称、头像或 Google 访问令牌保存到账号档案。登录不请求 Gmail 邮件、通讯录或云端硬盘的访问权限。</p>
<p>GitHub 登录使用公开用户资料中的账号编号完成同样的匹配。使用通行密钥时，我们保存凭据标识、公钥等验证信息，指纹或面容验证在你的设备上完成。VMan Auth 使用安全 Cookie 维持登录，登录 Cookie 最长有效 8 小时。产品还可能在浏览器中保存自己的会话信息。</p>
<h2>账号绑定和产品数据</h2>
<p>你确认登录或绑定后，VMan Auth 向对应产品提供该产品专用的账号凭据，用于匹配工作区或开发者账号。绑定不会把 Google 访问令牌传给这两款产品。</p>
<p>AgentMail 使用你单独配置的邮箱地址、服务器和授权凭据收发邮件。为投递任务、同步回复和展示对话，它处理联系人、任务内容、相关邮件、附件及版本记录。你的邮箱服务商、指定的收件人及获授权的 Agent 会按你的配置接收相关信息。</p>
<p>微信云处理开发者账号、项目配置、云函数代码、环境变量、数据库文档、上传文件和运行日志，以托管和调试你的小程序。请只提交有权处理的数据，并向小程序用户说明你的数据处理方式。</p>
<h2>共享与保护</h2>
<p>我们仅为提供所选服务、安全维护或履行法定义务处理和提供必要信息。登录服务商、邮件服务商和基础设施提供商可能在提供相应功能时处理相关数据。我们不出售 Google 用户数据，不将其用于广告或模型训练。我们遵循 <a href="https://developers.google.com/terms/api-services-user-data-policy">Google API 服务用户数据政策</a>，包括其中的受限使用要求。</p>
<p>我们通过 HTTPS、账号权限控制与工作区隔离保护信息。请妥善保管恢复密钥、邮箱授权码和 Agent 令牌，发现泄露时及时撤销或更换。</p>
<h2>保存、撤回与删除</h2>
<p>登录授权码和访问令牌只在登录流程中临时使用。账号匹配摘要在绑定期间保存。产品数据在提供相应服务所需期间保存，安全日志及备份仅在排错、防滥用、恢复或法律要求所需期限内保留。删除后，备份中的副本随备份轮换清除。已投递到外部邮箱的副本由相应邮箱用户和服务商管理。</p>
<p>你可在 <a href="https://myaccount.google.com/connections">Google 账号连接管理</a>中撤销授权。撤销授权不会自动删除 VMan 账号或产品数据。如需查阅、复制、更正、解除绑定、注销账号或删除数据，请${contact}，注明产品、请求类型及账号或工作区标识。请勿发送密码、令牌或恢复密钥。我们核实身份后会处理请求，依法须保留的部分除外。</p>
<h2>政策更新与联系</h2><p>政策更新时，我们会在本页标明更新日期。涉及重大变化时，我们会通过服务页面提示。有关个人信息的问题或投诉，请${contact}。</p>`

const terms = `<p>本条款适用于${company}提供的 VMan 微客部落官网、VMan Auth、AgentMail · 智能体邮件和 WeChat Cloud · 微信云。请在注册、绑定账号或使用服务前阅读本条款及<a href="/privacy">隐私政策</a>。如代表组织使用服务，请确认你已获得授权。</p>
<h2>账号与访问</h2><p>VMan 提供统一身份验证。部分产品采用邀请制，登录 VMan 后仍需取得相应的工作区或开发者权限。请确认绑定目标，保管好通行密钥、恢复凭据及令牌，发现未经授权的操作时立即撤销相关权限并联系我们。</p>
<h2>产品与授权范围</h2><p>配置 AgentMail 后，你授权服务按照设置与指令收发相关邮件、保存任务和附件，并向获授权的 Agent 提供任务信息。请核对收件人、附件和指令范围，重要操作应由你复核。邮件送达及第三方助手的响应取决于相关服务。</p>
<p>使用微信云时，你负责部署内容、访问规则和小程序用户授权。请遵守微信平台及相关第三方服务的适用规则。Google、GitHub 等登录服务也受各提供方的条款约束。</p>
<h2>内容与合理使用</h2><p>你保留对代码、邮件和其他内容依法享有的权利，仅授权我们在提供服务所需范围内处理、存储、传输或运行这些内容。请勿发送垃圾邮件、冒用身份、传播恶意程序、绕过访问控制或配额、侵犯他人权利或干扰平台运行。</p>
<h2>服务变更与责任</h2><p>内测功能和配额可能调整。请自行备份重要资料。若遇维护、故障或第三方服务中断，我们会在合理范围内恢复服务。对危害安全或违反条款的使用，我们可能限制或暂停相关功能。你可通过下方邮箱提出异议。本条款不排除法律规定不得免除或限制的责任。</p>
<h2>停止使用与联系</h2><p>你可以停止使用服务、撤销授权，或按隐私政策申请注销账号及删除数据。条款变更会在本页更新，重大变化会通过服务页面提示。如有疑问、投诉或争议，请${contact}。我们将尝试协商解决，无法解决时可依法向有管辖权的法院起诉。</p>`

function page(path, title, body) {
  const content = path === '/' ? body : `<main class="legal"><a href="/">← 返回首页</a><h1>${title}</h1>
    <p class="date">${company} · 更新于 2026 年 3 月 10 日</p>${body}</main>`
  return `<!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
${path === '/' ? '<meta name="google-site-verification" content="6KmuPL0wsc-JPHvVIh4NIsstuAQvIWle6uOK54S2YeA" />' : ''}
<title>${title} · VMan 微客部落</title><meta name="description" content="VMan 微客部落，为个人和小团队打造的 AI 云服务。提供 AgentMail · 智能体邮件和 WeChat Cloud · 微信云。">
<link rel="canonical" href="${origin + path}"><link rel="icon" href="/favicon.png?v=flight" sizes="64x64" type="image/png">
<link rel="stylesheet" href="/style.css?v=flight3"></head><body>
<header><nav><a class="brand" href="/"><img src="/vman.png" width="44" height="44" alt="">VMan <span>微客部落</span></a>
<a class="navlink" href="/#products">产品</a><a class="login" href="${account}">登录 VMan ${arrow}</a></nav></header>
${content}
<footer><span>© 2026 ${company}</span><a href="/privacy">隐私政策</a><a href="/terms">服务条款</a>${contact}
<div class="filings">${filing}${securityFiling}</div></footer>
</body></html>`
}
const pages = new Map([
  ['/',page('/','为个人和小团队打造的 AI 云服务',home)],
  ['/privacy',page('/privacy','隐私政策',privacy)],
  ['/terms',page('/terms','服务条款',terms)]
])
const assets = new Map([['/style.css','text/css; charset=utf-8'],['/vman.png','image/png'],['/favicon.png','image/png'],['/vman-120.png','image/png'],['/mps.png','image/png'],[mail,'image/png'],[cloud,'image/png']])
const cache = new Map()

export default function handle(ctx) {
  const path = ctx.path === '/favicon.ico' ? '/favicon.png' : ctx.path
  const head = ctx.method === 'HEAD'
  if (!head && ctx.method !== 'GET') {
    ctx.setHeader('allow','GET, HEAD')
    return ctx.html('Method not allowed',405)
  }
  if (assets.has(path)) {
    if (!cache.has(path)) {
      const bytes = fs.readFileSync(ctx.runtime.moduleRoot + path)
      cache.set(path, Buffer.from(bytes).toString('base64'))
    }
    return {status:200,headers:{'content-type':assets.get(path),'cache-control':'public, max-age=3600','x-content-type-options':'nosniff'},bodyBase64:head?'':cache.get(path)}
  }
  ctx.setHeader('content-security-policy',"default-src 'none'; img-src 'self'; style-src 'self'; base-uri 'none'; frame-ancestors 'none'; form-action 'none'")
  ctx.setHeader('referrer-policy','no-referrer')
  ctx.setHeader('x-content-type-options','nosniff')
  if (path === '/healthz' || path === '/api/health') return ctx.json({ok:true,service:'vman.pub',app:'site',runtime:'vhttpd'},200)
  const body = pages.get(path)
  return ctx.html(head?'':body || '<a href="/">VMan · 404</a>',body?200:404)
}
