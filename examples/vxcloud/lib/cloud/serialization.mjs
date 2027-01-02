// PollyDB's pg wire adapter can expose SQLSTATE only in the server error line.
export function serializationAbort(error) {
  return /^pg (?:exec|query|transaction|commit) error: "ERROR:\s+40001:/.test(error?.message || '')
    || /(?:^|\n)ERROR:\s+could not serialize access due to concurrent update\s*$/.test(error?.message || '')
    || error?.code === '40001' || error?.sqlState === '40001'
    || /(?:^|\n)ERROR:\s+40001:/.test(error?.message || '');
}

// Only fixed SQL or a database-only transaction. Never replay a business callback.
export const insertWithRetry = retryDatabase;
export async function retryDatabase(write) {
  for (let attempt = 0; ; attempt++) {
    try { return await write(); }
    catch (error) {
      if (attempt >= 10 || !serializationAbort(error)) throw error;
      await new Promise(resolve => setTimeout(resolve, Math.min(160, 8 << attempt) + Math.floor(Math.random() * 48)));
    }
  }
}

// Runtime scopes must track the entire retry cycle as one pending operation.
// Standalone console/Relay scopes expose only a native transaction.
export function metadataTransaction(scope, work) {
  return scope.metadataTransaction ? scope.metadataTransaction(work)
    : retryDatabase(()=>scope.transaction(work));
}
