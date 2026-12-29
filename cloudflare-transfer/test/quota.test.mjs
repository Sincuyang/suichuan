import assert from "node:assert/strict";
import test from "node:test";
import worker from "../src/index.js";

const code = "ABCDEFGHJKLM";
const file = "a".repeat(32);
const path = "https://local.test/v1/transfers/" + code;
const chunk = path + "/files/" + file + "/chunks/0";
function fixture(status, expires = Date.now() + 3600000) {
  const calls = [];
  const row = { code, status, expires_at: expires, one_time: 0 };
  const env = {
    FILE_TRANSFER_ADMIN_TOKEN: "test",
    DB: {
      prepare(sql) {
        return {
          bind(){return this;},
          async first() {
            calls.push("read");
            return sql.includes("FROM transfers ") ? row : {uploaded:1,ciphertext_size:32};
          },
          async all() {
            calls.push("list");
            return {results:[{uploaded:1, file_id:file,chunk_index:0}, {uploaded:0, file_id:file,chunk_index:1}]};
          },
          async run() {
            calls.push(sql.split(" ")[0]);
            return {meta:{changes:1}};
          }
        };
      }
    },
    FILES: {
      async get(){calls.push("kvRead");return new ArrayBuffer(32);},
      async put(){calls.push("kvWrite");},
      async delete(){calls.push("kvDelete");}
    }
  };
  const request=(url, method="GET")=>worker.fetch(new Request(url, {
    method, headers:{Authorization:"Bearer test"}, body: method==="PUT"?new Uint8Array(32):undefined
  }),env);
  return {env, request,calls};
}
test("重复查询过期码只读，不逐片删除",async()=>{
  const {request,calls}=fixture("ready",Date.now()-10);
  for(const url of [path,chunk])assert.equal((await request(url)).status,410);
  assert.deepEqual(calls,["read","read"]);
});
test("定时清理只执行一条有上限的 D1 语句",async()=>{
  const {env,calls}=fixture("ready");
  const pending=[];
  await worker.scheduled({},env,{waitUntil:task=>pending.push(task)});
  await Promise.all(pending);
  assert.deepEqual(calls,["DELETE"]);
});
test("取消只清理已上传部分，终态重复取消零写入", async()=>{
  const fresh=fixture("uploading");
  assert.equal((await fresh.request(path,"DELETE")).status,200);
  assert.deepEqual(fresh.calls,["read","UPDATE","list","kvDelete"]);
  const done=fixture("cancelled");
  assert.equal((await done.request(path,"DELETE")).status,200);
  assert.deepEqual(done.calls,["read"]);
});
test("已确认分片重试不重复写，普通下载不写 D1",async()=>{
  const retry=fixture("uploading");
  assert.equal((await retry.request(chunk,"PUT")).status,200);
  assert.deepEqual(retry.calls,["read","read"]);
  const read=fixture("ready");
  assert.equal((await read.request(chunk)).status,200);
  assert.deepEqual(read.calls,["read","read","kvRead"]);
});
