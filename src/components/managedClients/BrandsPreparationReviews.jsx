import {useEffect,useState,useRef} from "react";
import {supabase} from "@/lib/supabaseClient";
import {Button} from "@/components/ui/button";

const label=s=>String(s||"").replaceAll("_"," ");
const money=c=>new Intl.NumberFormat("en-ZA",{style:"currency",currency:"ZAR"}).format(c/100);
async function rpc(token,name,body={},signal){
 const r=await fetch(import.meta.env.VITE_SUPABASE_URL+"/rest/v1/rpc/"+name,{method:"POST",cache:"no-store",signal,headers:{apikey:import.meta.env.VITE_SUPABASE_ANON_KEY,Authorization:"Bearer "+token,"Content-Type":"application/json"},body:JSON.stringify(body)});
 if(!r.ok)throw Error("Review request failed");
 return name==="admin_finish_brands_preparation_review"?null:r.json();
}
export default function BrandsPreparationReviews(){
 const [session,setSession]=useState(null);
 useEffect(()=>{
  if(!supabase)return;
  const {data:{subscription}}=supabase.auth.onAuthStateChange((_event,next)=>setSession(next?.user?.is_anonymous?null:next));
  return()=>subscription.unsubscribe();
 },[]);
 if(!session)return <p className="text-sm text-slate-500">Sign in to review merchant submissions.</p>;
 return <ReviewQueue key={session.user.id} token={session.access_token}/>;
}
function ReviewQueue({token}){
 const [rows,setRows]=useState([]);
 const [loading,setLoading]=useState(true);
 const [error,setError]=useState("");
 const [refresh,setRefresh]=useState(0);
 const [selected,setSelected]=useState(null);
 const [feedback,setFeedback]=useState("");
 const [saving,setSaving]=useState(false);
 const pending=useRef(false);
 const alive=useRef(false);
 useEffect(()=>{alive.current=true;return()=>{alive.current=false;};},[]);
 useEffect(()=>{
  const controller=new AbortController();setLoading(true);setError("");setRows([]);setSelected(null);setFeedback("");
  rpc(token,"admin_list_brands_preparation_reviews",{},controller.signal).then(data=>{if(!Array.isArray(data))throw Error("Invalid response");if(!controller.signal.aborted)setRows(data);}).catch(()=>{if(!controller.signal.aborted)setError("Queue unavailable or you do not have review access.");}).finally(()=>{if(!controller.signal.aborted)setLoading(false);});
  return()=>controller.abort();
 },[token,refresh]);
 const review=rows.find(r=>r.id===selected);
 async function finish(status){
  if(!review||review.status!=="submitted"||!feedback.trim()||pending.current)return;
  if(!window.confirm("Send this feedback to the merchant? This does not approve launch or production."))return;
  pending.current=true;setSaving(true);setError("");
  try{await rpc(token,"admin_finish_brands_preparation_review",{p_id:review.id,p_status:status,p_feedback:feedback.trim()});if(alive.current)setRefresh(x=>x+1);}
  catch{if(alive.current)setError("Feedback could not be saved. Refresh to check if another reviewer completed it.");}
  finally{pending.current=false;if(alive.current)setSaving(false);}
 }
 return <section className="rounded-2xl border bg-white p-5 space-y-4">
 <header className="flex flex-wrap items-center justify-between gap-3"><div><p className="text-xs uppercase tracking-widest text-slate-500">Joint X / Brands</p><h2 className="text-xl font-semibold mt-1">Merchant preparation reviews</h2><p className="text-sm text-slate-500 mt-1">Submitted snapshots only · latest 100, pending first</p></div><Button variant="outline" disabled={loading||saving} onClick={()=>setRefresh(x=>x+1)}>Refresh</Button></header>
 {error&&<p role="alert" className="text-sm text-red-700">{error}</p>}
 {loading?<p role="status" className="text-sm">Loading reviews…</p>:!error&&!rows.length?<p className="text-sm text-slate-500">No merchant submissions yet.</p>:<div className="grid gap-2">{rows.map(r=><button key={r.id} type="button" disabled={saving} aria-pressed={selected===r.id} onClick={()=>{setSelected(r.id);setFeedback("");setError("");}} className={"rounded-xl border p-3 text-left "+(selected===r.id?"bg-violet-50 border-violet-300":"hover:bg-slate-50")}><p className="font-medium break-words">{r.snapshot?.brand_name||"Unnamed brand"}</p><p className="text-xs text-slate-500 mt-1">{label(r.status)} · revision {r.revision} · {r.snapshot?.plan} · {r.snapshot?.products?.length||0} products</p></button>)}</div>}
 {review&&<div className="rounded-xl border p-4 space-y-4"><h3 className="font-semibold">Submitted revision {review.revision}</h3>{review.current_revision!==review.revision&&<p className="text-sm text-amber-800">The merchant has saved a newer revision. Review only this snapshot.</p>}<p className="text-sm whitespace-pre-wrap break-words">{review.snapshot?.description}</p><p className="text-sm">Production: {label(review.snapshot?.production)} · Layout: {label(review.snapshot?.appearance?.layout)} · Palette: {label(review.snapshot?.palette)}</p><p className="text-sm break-words">Headline: {review.snapshot?.appearance?.heroTitle||"Default"}</p>
 <div className="space-y-2">{(review.snapshot?.products||[]).map(p=>{const d=review.snapshot?.product_details?.[p.id];return <details key={p.id} className="rounded-lg border p-3"><summary className="cursor-pointer text-sm font-medium break-words">{p.name} · {money(p.cents)}</summary><p className="mt-2 text-sm whitespace-pre-wrap break-words">{d?.description||"No additional description"}</p><p className="mt-2 text-xs">SKU: {d?.sku||"—"} · {label(d?.source)} · {label(d?.availability)}</p>{(d?.variants||[]).map(v=><p key={v.id} className="text-xs break-words mt-1">{v.size} {v.colour} · {v.sku||"No SKU"} · {v.cents==null?"Base price":money(v.cents)}</p>)}{d?.manufacturing&&<div className="mt-3 rounded-lg bg-slate-50 p-3 text-xs break-words"><p>Artwork: {label(d.manufacturing.artworkStatus)}</p><p>Blank reference: {d.manufacturing.blankId||"Not selected"}</p><p>Print references: {(d.manufacturing.printIds||[]).join(", ")||"None"}</p><p>Add-on references: {(d.manufacturing.addonIds||[]).join(", ")||"None"}</p><p className="whitespace-pre-wrap">{d.manufacturing.notes}</p></div>}</details>})}</div>
 {review.status==="submitted"?<><label className="block text-sm font-medium">Feedback visible to merchant<textarea maxLength={1500} rows={4} disabled={saving} className="mt-2 w-full rounded-lg border p-3 text-sm" value={feedback} onChange={e=>setFeedback(e.target.value)} /></label><div className="flex flex-wrap gap-2"><Button variant="outline" disabled={saving||!feedback.trim()} onClick={()=>finish("changes_requested")}>Request changes</Button><Button disabled={saving||!feedback.trim()} onClick={()=>finish("reviewed")}>Mark reviewed</Button></div></>:<p className="whitespace-pre-wrap break-words text-sm">{review.feedback}</p>}
 <p className="text-xs text-slate-500">No private images, payment credentials or publishing authority are included.</p></div>}
 </section>;
}
