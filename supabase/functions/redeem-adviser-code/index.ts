import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";
const cors={"Access-Control-Allow-Origin":"*","Access-Control-Allow-Headers":"authorization, x-client-info, apikey, content-type","Access-Control-Allow-Methods":"POST, OPTIONS"};
const json=(body:unknown,status=200)=>new Response(JSON.stringify(body),{status,headers:{...cors,"Content-Type":"application/json"}});
function phone(v:string){
  const ascii=v.replace(/[۰-۹٠-٩]/g,ch=>{
    const persian="۰۱۲۳۴۵۶۷۸۹",arabic="٠١٢٣٤٥٦٧٨٩";
    const p=persian.indexOf(ch);if(p>=0)return String(p);
    const a=arabic.indexOf(ch);return a>=0?String(a):ch;
  });
  const d=ascii.replace(/[^0-9]/g,"");
  if(d.startsWith("0098"))return "+"+d.slice(2);
  if(d.startsWith("98"))return "+"+d;
  if(d.startsWith("0")&&d.length===11)return "+98"+d.slice(1);
  if(d.length===10&&d.startsWith("9"))return "+98"+d;
  throw new Error("شماره موبایل معتبر ایران وارد کنید.");
}
async function hash(v:string){const d=await crypto.subtle.digest("SHA-256",new TextEncoder().encode(v));return Array.from(new Uint8Array(d),x=>x.toString(16).padStart(2,"0")).join("");}
Deno.serve(async req=>{if(req.method==="OPTIONS")return new Response("ok",{headers:cors});if(req.method!=="POST")return json({error:"Method not allowed"},405);
const url=Deno.env.get("SUPABASE_URL"),key=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");if(!url||!key)return json({error:"تنظیمات امن سرور ناقص است."},500);
let body:{code?:string;phone?:string;password?:string};try{body=await req.json();}catch{return json({error:"درخواست نامعتبر است."},400);}
const activation=(body.code??"").toUpperCase().replace(/[^A-Z0-9]/g,""),password=body.password??"";
if(activation.length!==16)return json({error:"کد فعال‌سازی معتبر نیست."},400);
if(password.length<10||password.length>128)return json({error:"رمز عبور باید حداقل ۱۰ نویسه داشته باشد."},400);
let normalized:string;try{normalized=phone(body.phone??"");}catch(e){return json({error:e instanceof Error?e.message:"شماره نامعتبر است."},400);}
const admin=createClient(url,key,{auth:{autoRefreshToken:false,persistSession:false}});
const {data:rows,error:consumeError}=await admin.rpc("consume_adviser_activation_code",{p_code_hash:await hash(activation),p_phone:normalized});
if(consumeError||!rows?.length)return json({error:"کد نامعتبر، منقضی، استفاده‌شده یا متعلق به شماره دیگری است."},400);
const invite=rows[0];
const {data:created,error:createError}=await admin.auth.admin.createUser({phone:normalized,password,phone_confirm:true,user_metadata:{full_name:invite.invite_full_name,provisioned_by_invite:invite.invite_id}});
if(createError||!created.user)return json({error:"ساخت حساب انجام نشد؛ کد مصرف شده است و مدیر باید کد تازه صادر کند."},409);
const {error:profileError}=await admin.from("profiles").upsert({id:created.user.id,full_name:invite.invite_full_name,phone:normalized,role:"adviser",is_active:true},{onConflict:"id"});
if(profileError){await admin.auth.admin.deleteUser(created.user.id);return json({error:"ثبت پروفایل ناموفق بود؛ حساب ناقص حذف شد. مدیر باید کد تازه صادر کند."},500);}
return json({success:true,adviser:{id:created.user.id,full_name:invite.invite_full_name,phone:normalized,role:"adviser"}},201);
});