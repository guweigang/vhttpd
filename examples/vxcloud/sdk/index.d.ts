export interface Options {
  env: string;
  endpoint?: string;
  wxApi?: object;
  maxUploadBytes?: number;
}
export interface CloudError extends Error { status?: number; requestId?: string; errMsg: string }
type Response<T> = T & { errMsg: string };
type Call<T> = {
  success?(value: Response<T>): void;
  fail?(error: CloudError): void;
  complete?(value: Response<T> | CloudError): void;
};
type Invocation<T> = { result: T; requestId?: string };
type Files = { fileList: Array<{fileID: string; status: number; errMsg?: string; tempFileURL?: string}> };
type Download = { tempFilePath: string; statusCode: number };
type Upload = { fileID: string };
export function init(options: Options): Client;
export function login(): Promise<{token: string; expiresAt: number}>;
export function clearSession(): void;
export function callFunction<T = unknown>(options: {name: string; data?: object} & Call<Invocation<T>>): Promise<Response<Invocation<T>>>;
export function uploadFile(options: {filePath: string; cloudPath: string} & Call<Upload>): Promise<Response<Upload>>;
export function downloadFile(options: {fileID: string} & Call<Download>): Promise<Response<Download>>;
export function getTempFileURL(options: {fileList: string[]} & Call<Files>): Promise<Response<Files>>;
export function deleteFile(options: {fileList: string[]} & Call<Files>): Promise<Response<Files>>;
export interface Client {
  login: typeof login;
  clearSession: typeof clearSession;
  callFunction: typeof callFunction;
  uploadFile: typeof uploadFile;
  downloadFile: typeof downloadFile;
  getTempFileURL: typeof getTempFileURL;
  deleteFile: typeof deleteFile;
}
