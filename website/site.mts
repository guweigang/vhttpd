import { readFileSync } from 'node:fs'
import { join } from 'node:path'

const pages = new Map([
  ['/', 'index.html'],
  ['/runtime', 'runtime.html'],
  ['/workbench', 'workbench.html'],
  ['/marketplace', 'marketplace.html'],
  ['/marketplace/paseo-relay', 'marketplace/paseo-relay.html'],
  ['/marketplace/codexbot', 'marketplace/codexbot.html'],
  ['/marketplace/acme', 'marketplace/acme.html'],
  ['/marketplace/wechat-cloud-functions', 'marketplace/wechat-cloud-functions.html'],
])

export default function handle(ctx) {
  const path = ctx.path.replace(/\/+$/, '') || '/'
  const english = path === '/en' || path.startsWith('/en/')
  ctx.setHeader('Content-Language', english ? 'en' : 'zh-CN')

  if (ctx.method !== 'GET' && ctx.method !== 'HEAD') {
    ctx.setHeader('Allow', 'GET, HEAD')
    return ctx.text(english ? 'Method Not Allowed' : '不支持此请求方法', 405)
  }

  if (path === '/docs') {
    ctx.setHeader('Location', 'https://guweigang.com/vhttpd/')
    return ctx.text('', 302)
  }

  const pagePath = english ? path.slice('/en'.length) || '/' : path
  const file = pages.get(pagePath)
  if (!file) {
    return ctx.text(english ? 'Not Found' : '页面未找到', 404)
  }

  const directory = english ? 'en' : ''
  const html = readFileSync(join(ctx.runtime.moduleRoot, 'public', directory, file), 'utf8')
  return ctx.html(html, 200)
}
