import {sha256Hex} from './crypto.mjs';
import {CloudError, invalid, record} from './cloud/errors.mjs';

const origin = 'https://api.weixin.qq.com';
const expired = new Set([40001, 40014, 42001]);
const unavailable = () => new CloudError('WECHAT_UNAVAILABLE');
const denied = () => new CloudError('WECHAT_FORBIDDEN');
const id = value => typeof value === 'string' && /^[A-Za-z0-9_-]{1,128}$/.test(value);

function fields(input, allowed) {
  if (!record(input) || Object.keys(input).some(key => !allowed.includes(key))) invalid('invalid WeChat options');
}

function page(path) {
  if (typeof path !== 'string' || !path || path.length > 1024 || !/^[a-zA-Z0-9_/-]+(?:\?[^\s#]*)?$/.test(path)
      || path.startsWith('/') || path.includes('//')) invalid('invalid mini program page');
  return path;
}

// Bind credentials and token state to one project, environment and credential revision.
export function createWechatGateway({projectId, envId, wxAppId, wxAppSecret}, request = fetch) {
  let cached, pending;
  async function post(path, payload, token, image = false, timeout = 4000) {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), timeout);
    try {
      const response = await request(origin + path + (token ? '?access_token=' + encodeURIComponent(token) : ''), {
        method: 'POST', redirect: 'error', signal: controller.signal,
        headers: {'content-type':'application/json'}, body: JSON.stringify(payload),
      });
      if (response.status !== 200 || response.redirected) throw unavailable();
      if (image) {
        const bytes = Buffer.from(await response.arrayBuffer());
        if (bytes.length > 512 * 1024) throw unavailable();
        const magic = bytes.subarray(0, 8).toString('hex');
        if (magic === '89504e470d0a1a0a' || magic.startsWith('ffd8ff')) return {buffer: bytes};
        if (bytes.length > 16384) throw unavailable();
        const result = JSON.parse(bytes.toString('utf8'));
        if (!Number.isInteger(result?.errcode) || !result.errcode) throw unavailable();
        return result;
      }
      const text = await response.text();
      if (text.length > 16384) throw unavailable();
      const result = JSON.parse(text);
      if (!record(result)) throw unavailable();
      return result;
    } catch {
      // Never propagate transport errors containing the token-bearing URL.
      throw unavailable();
    } finally { clearTimeout(timer); }
  }

  async function accessToken() {
    if (cached?.until > Date.now()) return cached.value;
    pending ??= post('/cgi-bin/stable_token', {
      grant_type:'client_credential', appid:wxAppId, secret:wxAppSecret, force_refresh:false,
    }).then(result => {
      if (result.errcode || typeof result.access_token !== 'string' || !result.access_token ||
          !Number.isFinite(result.expires_in) || result.expires_in <= 60) throw unavailable();
      cached = {value:result.access_token, until:Date.now() + (result.expires_in - 60) * 1000};
      return cached.value;
    }).finally(() => { pending = undefined; });
    return pending;
  }

  return async (scope, method, input) => {
    const {OPENID, APPID} = scope.identity;
    if (!projectId || !envId || !wxAppId || !wxAppSecret || scope.appId !== projectId ||
        scope.env !== envId || APPID !== wxAppId || !id(OPENID)) throw denied();
    let path, body;
    switch (method) {
      case 'security.msgSecCheck': {
        fields(input, ['openid','content','scene','version']);
        const {content, scene, version} = input;
        if (input.openid !== undefined && input.openid !== OPENID) throw denied();
        if (version !== 2 || ![1,2,3,4].includes(scene) || typeof content !== 'string' ||
            !content.trim() || [...content].length > 2500) invalid('invalid text check');
        path = '/wxa/msg_sec_check';
        body = {content, scene, version, openid:OPENID};
        break;
      }
      case 'wxacode.get':
        fields(input, ['path','width']);
        path = '/wxa/getwxacode';
        body = {path:page(input.path), width:input.width ?? 430};
        if (!Number.isInteger(body.width) || body.width < 280 || body.width > 1280) invalid('invalid code width');
        break;
      case 'subscribeMessage.send': {
        fields(input, ['touser','templateId','page','data','miniprogramState','lang']);
        const {touser, templateId, data, miniprogramState = 'formal', lang = 'zh_CN'} = input;
        if (!id(touser) || !id(templateId) || !record(data) || !Object.keys(data).length ||
            Object.keys(data).length > 20 || !['developer','trial','formal'].includes(miniprogramState) ||
            !['zh_CN','zh_TW','en','zh_HK'].includes(lang)) invalid('invalid subscription');
        const values = {};
        for (const [key, field] of Object.entries(data)) {
          fields(field, ['value']);
          if (!/^[a-zA-Z][a-zA-Z0-9_]{0,63}$/.test(key) || typeof field.value !== 'string' ||
              field.value.length > 1024) invalid('invalid subscription field');
          values[key] = {value:field.value};
        }
        path = '/cgi-bin/message/subscribe/send';
        body = {touser, template_id:templateId, data:values, miniprogram_state:miniprogramState, lang};
        if (input.page !== undefined) body.page = page(input.page);
        // Same AppID can be used in more than one environment. Only address a
        // recipient registered by this environment's authenticated login flow.
        const userId = sha256Hex(projectId + ':' + envId + ':' + touser);
        const result = await scope.query('SELECT user_id FROM wcf_users WHERE user_id = $1 AND app_id = $2 AND open_id = $3',
          [userId, projectId, touser]);
        if (result.rows.length !== 1) throw denied();
        break;
      }
      default: invalid('unsupported WeChat operation');
    }
    const send = async token => {
      scope.check();
      return post(path, body, token, method === 'wxacode.get', Math.max(1, Math.min(4000, scope.deadlineAt - Date.now())));
    };
    const token = await accessToken();
    let result = await send(token);
    if (expired.has(result.errcode)) {
      if (cached?.value === token) cached = undefined;
      scope.check();
      result = await send(await accessToken());
    }
    if (method === 'wxacode.get' && Buffer.isBuffer(result.buffer)) return {buffer:result.buffer};
    if (!Number.isInteger(result.errcode)) throw unavailable();
    if (result.errcode !== 0) {
      const error = new CloudError('WECHAT_REJECTED');
      error.errCode = result.errcode;
      throw error;
    }
    if (method === 'security.msgSecCheck') {
      const suggest = result.result?.suggest;
      if (!['pass','review','risky'].includes(suggest)) throw unavailable();
      return {errCode:0, result:{suggest}};
    }
    return {errCode:0, errMsg:'ok'};
  };
}
