# Google Play — תשובות מוכנות

כל מה שצריך להעתיק ל-Play Console. התמונות נמצאות בתיקייה `store_assets/`.

## פרטי האפליקציה
- **שם:** DriveBond – לדבר עם חברים על הדרך (עד 30 תווים; שם החבילה נשאר app.drivetalk.drivetalk)
- **שפת ברירת מחדל:** עברית (he-IL)
- **אפליקציה או משחק:** אפליקציה
- **חינם או בתשלום:** חינם
- **שם החבילה ב-Google Play (נרשם ב-Play Console, לתמיד):** `app.drivetalk.drivetalk` (כמו ה-APK לבודקים). ברישום הראשון ב-Play Console נרשם בטעות `app.drietalk.drivetalk`, ולכן פותחים אפליקציה חדשה בשם הנכון.
- **קישורי הזמנה שנפתחים ישר באפליקציה:** כדי שיעבדו גם בגרסת החנות, צריך להוסיף ל-`invite_site/.well-known/assetlinks.json` את טביעת האצבע SHA-256 של מפתח החתימה של Google (Play Console ← Test and release ← App integrity). עד אז הקישור נפתח בדפדפן, ומשם "פתיחה באפליקציה" או קוד.
- **הקובץ להעלאה:** `drivetalk.aab` מדף ההורדה. הוא נבנה לבד עם כל גרסה, ומספר הגרסה עולה לבד.
- **חתימה:** "Play App Signing". Google מנהלת את מפתח החתימה, והמפתח שלנו משמש רק להעלאה.

## דף החנות
**תיאור קצר (עד 80 תווים):**
> הזמן המת שלך + הזמן המת שלהם = שיחה טובה. בלי לתאם מראש.

**תיאור מלא:**
> מתי דיברת בפעם האחרונה עם חבר טוב — סתם, בלי סיבה?
>
> כל יום אנחנו מבלים שעה בפקקים, בהליכות ובהפסקות. באותו זמן בדיוק, גם החברים שלנו. אף אחד לא מתקשר, כי "אולי הוא עסוק".
>
> DriveBond יודעת מתי שניכם פנויים — ומחברת.
>
> 🚗 בפקק? רואים מי מהחברים פנוי עכשיו: בנסיעה, בהליכה, בהפסקה — ומי בשיחה.
> 🤝 שיחה מתחילה רק כששניכם אומרים "כן". אף אחד לא מופרע.
> 📞 "כן" — והטלפון כבר מחייג, בשיחה רגילה.
> 🎙️ בנסיעה: מסך פשוט, כפתורים ענקיים, ותשובה בקול.
> ⭐ אתה מחליט עם מי: דירוג לכל חבר, ומי שלא בא לך — לא יוצע.
> 🔒 בלי פיד, בלי לייקים, בלי מיקום ובלי הקלטות. אנשי הקשר נשארים בטלפון; רק מספרים מוצפנים יוצאים ממנו.
>
> הזמן המת שלך. הזמן המת שלהם. שיחה אחת טובה.

**באנגלית (1.2.3):** ב-Play Console: דף החנות הראשי ← "ניהול תרגומים" ← הוספת שפה: English (United States) ← מדביקים:

**Short description (up to 80 characters):**
> Your dead time + their dead time = a good talk. No planning ahead.

**Full description:**
> When did you last talk to a good friend — just because?
>
> Every day we spend an hour in traffic, on walks and on breaks. So do our friends, at the very same time. Nobody calls, because "maybe they're busy".
>
> DriveBond knows when you're both free — and connects you.
>
> 🚗 Stuck in traffic? See which friends are free right now: driving, walking, on a break — and who's in a call.
> 🤝 A call starts only when you both say "yes". Nobody gets disturbed.
> 📞 "Yes" — and the phone is already dialing, as a regular call.
> 🎙️ While driving: a simple screen, huge buttons, and answers by voice.
> ⭐ You decide with whom: rate each friend, and anyone you'd rather not — won't be suggested.
> 🔒 No feed, no likes, no location and no recordings. Your contacts stay on the phone; only encrypted numbers leave it.
>
> Your dead time. Their dead time. One good talk.

**תמונות:**
- **אייקון:** `icon-512.png`
- **תמונה ראשית:** `feature-1024x500.png` ("מתי דיברתם בפעם האחרונה?")
- **צילומי טלפון (בסדר הזה):** `phone-1.png` … `phone-7.png`: שתי הראשונות מספרות את הרעיון, ואחריהן מסכי האפליקציה עם כותרת. המקורות ב-`store_assets/src/`. כולם להורדה ב-https://fenetnet.github.io/Drivetalk/store.html

**קטגוריה:** תקשורת (Communication).

## מדיניות פרטיות (Privacy policy)
- **הקישור:** https://fenetnet.github.io/Drivetalk/privacy.html (נבנה מ-`docs/privacy.md` ע"י `tool/privacy_page.py`).
- **מייל ליצירת קשר:** fenet.net@gmail.com (כבר בפנים). את אותו מייל שמים ב-Play Console בשדה "Contact details" ← Email.

## גישה לאפליקציה (App access)
"All functionality is available without special access". נרשמים עם שם בלבד (מספר טלפון רשות), בלי סיסמה.
כלי הניהול של הבעלים מוסתר (לחיצה ארוכה על "בדיקת עדכון"), כך שאין למשתמשים אזור מוגבל (D-082).

## פרסומות (Ads)
אין פרסומות (No).

## דירוג תוכן (Content rating)
- **קטגוריה:** Social / Communication.
- **משתמשים מתקשרים זה עם זה:** כן.
- **משתפים מיקום:** לא.
- **רכישות דיגיטליות:** לא.
- **אלימות, מין, שפה, הימורים, סמים:** לא.

## קהל יעד (Target audience)
18 ומעלה בלבד.

## בטיחות מידע (Data safety)
- **האם אוספים מידע?** כן.
- **האם משתפים מידע עם צד שלישי?** לא. מספר הטלפון נמסר לחבר רק כששניהם אישרו שיחה. זו העברה ביוזמת המשתמש, ולא "שיתוף".
- **מוצפן בהעברה:** כן (HTTPS).
- **אפשר לבקש מחיקה:** כן. באפליקציה: הגדרות ← "למחוק את החשבון והמידע שלי". הקישור לאינטרנט (Delete account URL): https://fenetnet.github.io/Drivetalk/delete.html
- **שירות השרת (Supabase):** מעבד את המידע בשבילנו, ולכן לא נחשב "שיתוף עם צד שלישי".
- **התראות (Firebase Cloud Messaging של Google):** גם הוא ספק שמעביר בשבילנו, ולכן לא "שיתוף". ההודעות "X בדרך" ו"X ניסה להשיג אותך" מכילות שם של חבר. הוא כבר מסומן למעלה ב-Name.

| סוג מידע (בטופס) | נאסף | רשות או חובה | למה |
| --- | --- | --- | --- |
| Personal info → Name | כן | חובה | App functionality, Account management |
| Personal info → User IDs | כן | חובה | App functionality, Account management (מזהה חשבון פנימי, לא שם משתמש) |
| Personal info → Email address | כן | רשות | App functionality, Account management (רק אם נכנסים עם Google) |
| Personal info → Phone number | כן | רשות | App functionality (חברים מוצאים זה את זה, שיחה רגילה) |
| Photos and videos → Photos | כן | רשות | App functionality (תמונת פרופיל) |
| Contacts | כן | רשות | App functionality (מספרים מוצפנים בלבד, ונשמרים רק של מי שמשתמש ב-DriveBond; שמות לא יוצאים מהטלפון) |
| App activity → App interactions | כן | חובה | App functionality, Analytics (שם פעולה ומשך בלבד; דירוג 0–5 לחברים; "פעיל לאחרונה" בימים; "בשיחה" כן/לא בזמן זמינות) |
| App activity → Other user-generated content | כן | רשות | App functionality, Fraud prevention/security (משוב ודיווח שהמשתמש כותב ושולח) |
| App info and performance → Crash logs | כן | חובה | Analytics (תיאור טכני של קריסה וגרסה; מקושר לחשבון) |
| Device or other IDs | כן | חובה | App functionality (זמינות ברקע; כתובת התראות של Firebase; נוצר לבד אחרי ההרשמה) |
| Location | לא | — | — |
| Audio | לא | — | זיהוי הדיבור נעשה בטלפון או בשירות של הטלפון. שום דבר לא נשמר אצלנו |

### בטיחות הנתונים — מסך אחרי מסך (ממשק בעברית)
1. **סקירה כללית:** "הבא".
2. **איסוף נתונים ואבטחה:**
   - האם האפליקציה אוספת או משתפת נתוני משתמשים? **כן**.
   - האם כל הנתונים מוצפנים בזמן ההעברה? **כן**.
   - איך נכנסים לחשבון: **"אחר"**. בתיבת ההסבר: `Users create an account by entering a display name only (anonymous sign-in). No password. Signing in with a Google account is optional.`
   - קישור למחיקת חשבון: קישור מדיניות הפרטיות (סעיף "מחיקה").
   - מחיקת חלק מהנתונים בלי למחוק חשבון: **לא** (לא חובה).
3. **סוגי נתונים:** מסמנים בדיוק את השורות "כן" שבטבלה למעלה.
4. **לכל סוג נתונים** (חלון קטן לכל אחד):
   - נאסף? **כן**. משותף? **לא**.
   - מעובד זמנית בלבד (ephemeral)? **לא**.
   - חובה או רשות: לפי הטבלה.
   - מטרות: לפי הטבלה.
5. **תצוגה מקדימה** ← "שמירה".

### הצהרה על "כוונה במסך מלא" (Full-screen intent) — נדרש מגרסה 157
- ב-Play Console ← תוכן האפליקציה ← **Full-screen intent** (כוונה במסך מלא).
- לבחור: האפליקציה **מבצעת ומקבלת שיחות** (Calling).
- בתיבת ההסבר: `While driving, a friend's request to talk opens the app like an incoming call, so the driver can answer "yes"/"no" by voice without touching the phone. The call itself goes through the phone's dialer.`

### שאר הטפסים בדף "תוכן האפליקציה"
- **מזהה פרסום (Advertising ID):** האפליקציה לא משתמשת בו (No).
- **אפליקציות ממשלתיות, תכונות פיננסיות, אפליקציות בריאות, אפליקציות חדשות:** הכל No / "אין".
- **הרשאות שירות בחזית (Foreground service):** סוג dataSync, ההסבר והסרטון למטה.

## הרשאות מיוחדות (אם Play Console שואל)
**Foreground service (dataSync):** Google עשויה לבקש גם סרטון קצר (קישור ל-YouTube, אפשר "לא רשום" / Unlisted). מספיקה הקלטת מסך של 20–30 שניות: לוחצים "יש לי זמן", יוצאים מהאפליקציה, רואים את ההתראה הקבועה, ולוחצים "עצור".

> When the user turns on availability (the "I'm free" button, the home-screen widget, a routine they set, or driving detection, which the user can turn off at sign-up), a short foreground service checks every 10 seconds whether a friend is also free and shows a notification "X is free — talk?". It stops when the availability ends (it always has an end time) or when the user taps Stop. The notification is visible the whole time.

**Foreground service — special use (מ-1.3.4, D-175):** באנדרואיד 15 ומעלה, לשירות מסוג dataSync יש מגבלה של 6 שעות ביממה, והיא קטעה נסיעות. מ-1.3.4 השירות מוגדר באנדרואיד 14 ומעלה כ"שימוש מיוחד" (specialUse), בלי מגבלת זמן, ו-dataSync נשאר לגרסאות ישנות יותר. ב-Play Console ← תוכן האפליקציה ← **הרשאות שירות בחזית**: מסמנים גם **Special use** ומדביקים:

> DriveBond keeps the user reachable for a consensual voice call with a friend while they drive or during a free window they chose. While active, a foreground service tells our server the user is available, reads incoming "X wants to talk — yes or no?" questions aloud so the driver never has to look at the screen, and listens for a spoken yes/no. It starts only from trip detection the user agreed to (Android's own permission; Activity Recognition or the car's Bluetooth) or the user's own action, shows a persistent notification with a Stop button the whole time, and ends with the trip or the chosen time. A dataSync service doesn't fit: it is not a data transfer, and its daily time limit on Android 15 cut users off mid-trip.

אותו סרטון שהוכן ל-dataSync מתאים גם כאן: לוחצים "יש לי זמן", יוצאים מהאפליקציה, רואים את ההתראה הקבועה, ולוחצים "עצור".

**Activity recognition:** זיהוי נסיעה (דלוק כברירת מחדל בהרשמה, אפשר לכבות, ואנדרואיד מבקש אישור נפרד). בלי מיקום.

**Ignore battery optimizations (REQUEST_IGNORE_BATTERY_OPTIMIZATIONS), אם שואלים:**
> DriveBond's core function is telling the user, while driving with the app closed, that a friend is free to talk — via a short foreground service during an availability window the user started (or driving detection, if it is on). Aggressive battery optimization on many devices stops this service mid-trip, so the user is asked once, with an explanation, to exempt the app. It is only asked from users who use background availability.

**Contacts:** מוצג מסך הסבר לפני הבקשה. נקראים רק מספרים, והם מוצפנים בטלפון.

## חשוב לדעת
- **חברים שהתקינו מהקישור:** צריך להסיר את הגרסה הזו לפני ההתקנה מהחנות. החתימה של Google שונה, ולכן החנות לא יכולה לעדכן מעליה.
- **מה קורה אחרי ההסרה:** נוצר משתמש חדש. מוסיפים שוב חברים מאנשי הקשר בכמה לחיצות. דירוגים, מעגלים ו"אשמח לדבר" לא עוברים.
- **שאר הטפסים:** Government apps, Financial features, Health, News: הכל No.

## עדכונים דרך Google Play
- **מי שהתקין מהחנות:** מקבל עדכון אוטומטי (כמו כל אפליקציה) **אחרי שמעלים** את קובץ ה-AAB החדש למסלול ב-Play Console. ההעלאה עדיין ידנית: מורידים `drivetalk.aab` מדף ההורדה ← Play Console ← המסלול (פנימי או סגור) ← "יצירת גרסה חדשה" ← העלאה ← שמירה ← פרסום.
- **בדיקה של Google:** בבדיקה פנימית העדכון זמין תוך דקות עד שעות. בבדיקה סגורה ובהפצה לכולם Google בודקת כל עדכון, מכמה שעות ועד כמה ימים.
- **העלאה אוטומטית (D-084):** כל גרסה עולה לבד לבדיקה פנימית, אחרי ההגדרה החד-פעמית:
  1. ב-Google Cloud: פרויקט, הפעלת "Google Play Android Developer API", חשבון שירות ומפתח JSON.
  2. ב-Play Console ← "משתמשים והרשאות": מזמינים את המייל של חשבון השירות עם הרשאת שחרור למסלולי בדיקה.
  3. ב-GitHub ← Settings ← Secrets and variables ← Actions: סוד בשם `PLAY_SERVICE_ACCOUNT_JSON` עם כל התוכן של קובץ ה-JSON.

## בקשת גישה להפצה לכולם (Production access): תשובות מוכנות
כותבים באנגלית. העובדות: בדיקה סגורה של 14 ימים, עם כ-20 בודקים.

**How easy was it to recruit testers?** → Somewhat easy / Easy (friends, family and colleagues who commute).

**Describe the engagement you received from testers:**
> About 20 testers (friends, family and colleagues who drive or walk daily) used DriveBond during their commutes for the 14 days. They marked themselves free, received questions while driving, answered by voice or with the buttons, and made real calls with each other through the phone's dialer. Several testers used it daily and reported issues as they found them.

**Summarize the feedback and how you collected it:**
> We collected feedback through a WhatsApp group with the testers, the in-app "Send feedback" and "Report a problem" screens (which attach technical details, never personal content), and anonymous crash reports. Main feedback: the voice "yes" was sometimes not recognized; the question should appear immediately on screen while driving; questions stayed open too long; after a call it was sometimes not possible to reach the same friend again; contacts saved in different number formats were not matched; the person who taps a friend should be the one who calls.

**Who is the intended audience?**
> Adults who spend time commuting, driving or walking and want to stay in touch with friends and family, by voice, at moments when both sides are free.

**How does your app provide value?**
> DriveBond turns dead time (commutes, traffic, walks) into real conversations. When the user and a friend are both free at the same moment, it suggests a call; the call starts only if both say yes. It works hands-free while driving (questions read aloud, answered by voice), never records calls, and never shares location.

**Expected installs in the first year:** → 0–10K (or the smallest option offered).

**What changes did you make based on the closed test?**
> We improved voice recognition (retry, longer listening, a beep when listening, a short spoken confirmation), opened the question full-screen while driving, shortened open questions to 30 seconds, fixed calls that stayed "in progress" after hanging up, matched contacts saved in different phone number formats, made the person who taps a friend the caller, added a test-drive practice screen, a home-screen widget, quiet hours per weekday, an in-app "report a problem", and a prompt when a needed permission is missing.

**How did you decide the app is ready?**
> Testers used it daily for two weeks; the main flows (marking free, being asked, answering by voice or buttons, calling, after-call) work reliably on several Android devices; crash reports are low; all issues raised by testers were fixed and verified in later builds; automated tests cover the main flows and the server.
