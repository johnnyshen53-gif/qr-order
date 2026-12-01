# QR 點餐系統（桌邊掃碼・同桌共享購物車）

## 檔案說明
| 檔案 | 用途 |
|---|---|
| `schema.sql` | 資料庫結構，在 Supabase 執行一次 |
| `config.js` | **唯一需要改的地方**：填入 Supabase 網址與金鑰、店名 |
| `index.html` | 客人掃 QR 後看到的點餐頁 |
| `admin.html` | 店家後台：接單、菜單管理、桌位與 QR code |
| `style.css` | 共用外觀（顏色、字型、按鈕） |

## 系統怎麼運作（白話版）
1. 每張桌子有一組亂數 **token**，印在 QR code 網址裡（`index.html?t=token`）。
2. 客人掃碼 → 輸入暱稱 → 點餐。資料庫靠 token 認出是哪一桌。
3. 同桌每個人加的菜都進到**同一個購物車**。有人一加，手機就在「這桌專屬頻道」喊一聲，同桌其他手機會馬上重新讀取（Supabase Realtime）。
4. 任何一人按「送出訂單」，整車變成一張訂單，**金額由資料庫計算**，客人改不了價格。
5. 店家後台即時跳出新單（可開提示音），按「開始製作 → 已上菜」，客人手機上的狀態也會跟著變。

## 第一次設定（約 15 分鐘）
1. **建立 Supabase 專案**：到 supabase.com → New project，名稱「QR點餐」，區域選 Tokyo（ap-northeast-1），密碼自己記好。
2. **建資料表**：專案左側 SQL Editor → 貼上 `schema.sql` 全部內容 → Run。（最下面有範例菜單和 A1～A3 桌，不要的話可以刪掉那段。）
3. **建店家帳號**：左側 Authentication → Users → Add user，輸入 email 和密碼（勾選 Auto Confirm）。
4. **把這個帳號設成管理員**：回到 SQL Editor 執行（email 換成你的）：
   ```sql
   insert into public.admins select id from auth.users where email = '你的email';
   ```
5. **關閉公開註冊**（建議）：Authentication → Sign In / Providers → 關掉 Allow new users to sign up。
6. **填設定**：Project Settings → API，把 Project URL 和 anon（或 publishable）key 填進 `config.js`。

## 在自己電腦試用
在這個資料夾開終端機執行：
```
python3 -m http.server 8000
```
然後瀏覽器開 `http://localhost:8000/admin.html` 登入，到「桌位與 QR code」按「開啟」就能模擬客人點餐。用兩個瀏覽器視窗開同一桌，就能看到購物車即時同步。

> 手機要掃得到，網站必須放到網路上（例如 GitHub Pages、Netlify、Cloudflare Pages，都免費）。上線後在後台把「客人點餐頁網址」改成正式網址，再列印 QR code。

## 安全設計
- 客人不能直接讀寫資料表，只能透過資料庫函式操作，而且必須帶正確的桌子 token。
- 只有登記在 `admins` 表裡的帳號能看訂單、改菜單（就算有人註冊了帳號也進不了後台）。
- QR code 貼紙外流時，可在後台按「換新 QR」，舊碼就會失效。
