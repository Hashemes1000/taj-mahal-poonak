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
function code(){const a="ABCDEFGHJKLMNPQRSTUVWXYZ23456789",b=new Uint8Array(16);crypto.getRandomValues(b);const s=Array.from(b,x=>a[x%a.length]).join("");return `TM-${s.slice(0,4)}-${s.slice(4,8)}-${s.slice(8,12)}-${s.slice(12)}`;}
async function hash(v:string){const d=await crypto.subtle.digest("SHA-256",new TextEncoder().encode(v));return Array.from(new Uint8Array(d),x=>x.toString(16).padStart(2,"0")).join("");}
Deno.serve(async req=>{if(req.method==="OPTIONS")return new Response("ok",{headers:cors});if(req.method!=="POST")return json({error:"Method not allowed"},405);
const url=Deno.env.get("SUPABASE_URL"),key=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY"),auth=req.headers.get("Authorization");if(!url||!key||!auth?.startsWith("Bearer "))return json({error:"نشست معتبر مدیر لازم است."},401);
const admin=createClient(url,key,{auth:{autoRefreshToken:false,persistSession:false}}),caller=createClient(url,Deno.env.get("SUPABASE_ANON_KEY")??key,{global:{headers:{Authorization:auth}},auth:{autoRefreshToken:false,persistSession:false}});
const {data:u,error:ue}=await caller.auth.getUser(auth.slice(7));if(ue||!u.user)return json({error:"نشست ورود معتبر نیست."},401);
const {data:p}=await admin.from("profiles").select("role,is_active").eq("id",u.user.id).maybeSingle();if(p?.role!=="manager"||p?.is_active!==true)return json({error:"فقط مدیر فعال اجازه صدور کد دارد."},403);
let body:{full_name?:string;phone?:string;expires_in_hours?:number};try{body=await req.json();}catch{return json({error:"درخواست نامعتبر است."},400);}
const name=(body.full_name??"").trim();if(name.length<2||name.length>120)return json({error:"نام باید بین ۲ تا ۱۲۰ نویسه باشد."},400);
let normalized:string;try{normalized=phone(body.phone??"");}catch(e){return json({error:e instanceof Error?e.message:"شماره نامعتبر است."},400);}
const hours=Number(body.expires_in_hours??72);if(!Number.isInteger(hours)||hours<1||hours>168)return json({error:"اعتبار کد باید بین ۱ تا ۱۶۸ ساعت باشد."},400);
const activation=code(),expires=new Date(Date.now()+hours*3600000).toISOString();
const {error}=await admin.rpc("issue_adviser_activation_code",{p_code_hash:await hash(activation),p_phone:normalized,p_full_name:name,p_created_by:u.user.id,p_expires_at:expires});
if(error)return json({error:"صدور کد انجام نشد؛ شماره یا درخواست را بررسی کنید."},400);
return json({success:true,activation_code:activation,phone:normalized,full_name:name,expires_at:expires},201);
});