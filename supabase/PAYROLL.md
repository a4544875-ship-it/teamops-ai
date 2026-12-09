# 私人薪資管理
正式工作台登入後，已授權的主管可以從「設定與備份」開啟。薪資名冊與案件工作區互相獨立。正式啟用前請先核對 GitHub Pages 使用的 Supabase 專案，再套用新增的薪資遷移。

## 主管首次設定

1. 在 Supabase Dashboard 的 Authentication → Users 核對主管帳號，複製它的 User UID。僅授權指定主管。
2. 在自己的電腦執行下列指令，將顯示的設定碼收入密碼管理器。只將第二行 SHA-256 雜湊填入 SQL Editor，並替換主管 UID。每次重發請產生一組新的設定碼與雜湊。
   ```sh
   node -e "const c=require('node:crypto'),s=c.randomBytes(32).toString('hex'); console.log(s); console.log(c.createHash('sha256').update(s).digest('hex'))"
   ```
   ```sql
   insert into teamops_payroll.supervisor(user_id,enrollment_hash,enrollment_expires_at)
   select u.id, decode('<SHA-256 雜湊>', 'hex'), now()+interval '30 minutes'
   from auth.users u
   where u.id='<主管 User UID>'::uuid and u.email_confirmed_at is not null
     and exists (select 1 from public.teamops_v2_workspaces w where w.owner_id=u.id)
   on conflict (user_id) do update
     set enrollment_hash=excluded.enrollment_hash,
         enrollment_expires_at=excluded.enrollment_expires_at,
         failures=0,retry_after=null
     where teamops_payroll.supervisor.password_hash is null;
   ```
3. 在正式工作台開啟「私人薪資管理」，直接在畫面輸入設定碼，自行建立獨立密碼。將畫面只顯示一次的復原碼保存在密碼管理器。再次輸入薪資密碼後可看到四位預設人員，並逐一建立起始月薪或時薪。

## 密碼復原與金鑰

忘記密碼時，主管先登入工作台，從薪資畫面輸入有效復原碼及新密碼。舊解鎖與舊復原碼立即失效。兩者皆遺失時，需由有權限的資料庫管理員依組織的身分驗證程序處理。一般工作台登入與重寄設定碼都不能重設已啟用的薪資密碼。

薪資模組由資料庫隨機產生 256 位元資料金鑰，交由 Supabase Vault 保存。帳冊及更正前的版本使用 AES-256 加密，保存相應 Vault 金鑰 ID。稽核查詢回傳操作、時間與版本，不回傳舊帳冊。bcrypt 驗證薪資密碼，解鎖令牌與復原碼僅儲存雜湊。帳冊藏在未授權給 API 角色的獨立 schema，薪資 RPC 會核對具名主管、仍有效的 Auth 工作階段及薪資令牌。

需要輪替金鑰時，以資料庫管理員交易依序鎖定主管列、讀取帳冊及舊金鑰、呼叫 `vault.create_secret` 產生新金鑰，並重新加密目前帳冊與更新金鑰 ID。舊金鑰仍用於稽核密文，須保留到相關稽核與備份的保留期結束。任何基礎設施備份含加密帳冊時，應使用受控的 Supabase 備份與復原權限。一般工作台 JSON 與案件 CSV 完全由原工作資料產生。

同一人同一生效日只保留一筆薪資。若日期或金額輸入錯誤，使用歷史紀錄上的「更正」。更正前版本會保存加密快照，後續調整前金額與比例會依生效日重算。未來生效資料不影響台北時間今日的薪資。跨月薪、時薪的調整會標記計薪方式變更，同單位的調整才計算百分比。
