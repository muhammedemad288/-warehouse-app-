const {test,expect}=require('@playwright/test');
for(const viewport of [{width:1440,height:900},{width:390,height:844},{width:320,height:740}]){
 test('V3 responsive login, password visibility and languages '+viewport.width,async({browser})=>{
 const c=await browser.newContext({viewport,serviceWorkers:'block'});
 await c.route('**/*',r=>new URL(r.request().url()).origin==='http://127.0.0.1:8765'?r.continue():r.abort());
 const p=await c.newPage(),errors=[];p.on('pageerror',e=>errors.push(e.message));
 await p.goto('http://127.0.0.1:8765/index.html');await expect(p.locator('#loginForm')).toBeVisible();await expect(p.locator('.v3-auth-art')).toBeVisible();
 for(const lang of ['en','zh','ar']){await p.locator('#authLanguageSelect').selectOption(lang);await expect(p.locator('html')).toHaveAttribute('dir',lang==='ar'?'rtl':'ltr');expect(await p.evaluate(()=>document.documentElement.scrollWidth<=innerWidth+1)).toBe(true);}
 await p.locator('#passwordToggle').click();await expect(p.locator('#loginPassword')).toHaveAttribute('type','text');await p.locator('#passwordToggle').click();await expect(p.locator('#loginPassword')).toHaveAttribute('type','password');
 expect(errors).toEqual([]);await c.close();
 });
}
