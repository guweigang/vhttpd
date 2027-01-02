const {createClient} = require('./client');

function init({env, endpoint = 'https://cloud.vman.pub', wxApi, maxUploadBytes} = {}) {
  if (typeof env !== 'string' || !/^env_[a-zA-Z0-9_-]{1,64}$/.test(env)) throw Error('INVALID_ENV');
  if (!/^(?:https:\/\/[a-z0-9.-]+(?::\d+)?|http:\/\/127\.0\.0\.1:\d+)\/?$/i.test(endpoint)) throw Error('INVALID_ENDPOINT');
  const baseURL = endpoint.replace(/\/$/, '') + '/v1/' + env;
  const client = createClient({baseURL, wxApi, maxUploadBytes, autoLogin:true});
  current = client;
  return client;
}

// Captured instances remain bound to their environment across later init calls.
let current;
exports.init = init;
for (const method of ['login','clearSession','callFunction','uploadFile','downloadFile','getTempFileURL','deleteFile']) {
  exports[method] = options => {
    if (!current) throw Error('INIT_REQUIRED');
    return current[method](options);
  };
}
