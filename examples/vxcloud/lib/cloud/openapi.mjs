// Fixed SDK surface shared by the hosted runtime and the Relay adapter.
export const methods = Object.freeze(['security.msgSecCheck','wxacode.get','subscribeMessage.send']);

export function openApiSurface(call) {
  return Object.freeze(Object.fromEntries(methods.map(method => {
    const [group, action] = method.split('.');
    return [group, Object.freeze({[action]: input => call(method, input)})];
  })));
}
