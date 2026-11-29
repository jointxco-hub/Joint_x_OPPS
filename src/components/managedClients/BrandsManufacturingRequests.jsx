import {useEffect,useRef,useState} from "react";
import {supabase} from "@/lib/supabaseClient";
import {Button} from "@/components/ui/button";
import BrandsManufacturingQuote from "@/components/managedClients/BrandsManufacturingQuote";
import BrandsProductionConfiguration from "@/components/managedClients/BrandsProductionConfiguration";

const label=s=>String(s||"").replaceAll("_"," ");
async function rpc(token,name,body={},signal){
 const r=await fetch(import.meta.env.VITE_SUPABASE_URL+"/rest/v1/rpc/"+name,{method:"POST",cache:"no-store",signal,headers:{apikey:import.meta.env.VITE_SUPABASE_ANON_KEY,Authorization:"Bearer "+token,"Content-Type":"application/json"},body:JSON.stringify(body)});
 if(!r.ok)throw Error("Enquiry request failed");
 return name==="admin_update_brands_manufacturing_request"?null:r.json();
}
export default function BrandsManufacturingRequests(){
 const [session,setSession]=useState(null);
 useEffect(()=>{
  if(!supabase)return;
  const {data:{subscription}}=supabase.auth.onAuthStateChange((_event,next)=>setSession(next?.user?.is_anonymous?null:next));
  return()=>subscription.unsubscribe();
 },[]);
 if(!session)return <p className="text-sm text-slate-500">Sign in to view manufacturing enquiries.</p>;
 return <Queue key={session.user.id} token={session.access_token}/>;
}
function Queue({token}){
 const [rows,setRows]=useState([]),[loading,setLoading]=useState(true),[error,setError]=useState(""),[refresh,setRefresh]=useState(0);
 const [selected,setSelected]=useState(null),[feedback,setFeedback]=useState(""),[saving,setSaving]=useState(false),[filter,setFilter]=useState("open");
 const pending=useRef(false),alive=useRef(false);
 useEffect(()=>{alive.current=true;return()=>{alive.current=false;};},[]);
 useEffect(()=>{
  const controller=new AbortController();setRows([]);setSelected(null);setFeedback("");setError("");setLoading(true);
  rpc(token,"admin_list_brands_manufacturing_requests",{},controller.signal).then(data=>{if(!Array.isArray(data))throw Error("Invalid response");if(!controller.signal.aborted)setRows(data);}).catch(()=>{if(!controller.signal.aborted)setError("Manufacturing queue unavailable or access denied.");}).finally(()=>{if(!controller.signal.aborted)setLoading(false);});
  return()=>controller.abort();
 },[token,refresh]);
 const visible=rows.filter(r=>filter==="all"||(filter==="open"?r.status!=="closed":r.status===filter));
 const r=visible.find(x=>x.id===selected);const s=r?.snapshot,m=s?.manufacturing;
 async function update(status){
  if(!r||r.status==="closed"||!feedback.trim()||pending.current)return;
  if(!window.confirm("Send this status and feedback to the merchant? No quotation, invoice or order will be created."))return;
  pending.current=true;setSaving(true);setError("");
  try{await rpc(token,"admin_update_brands_manufacturing_request",{p_id:r.id,p_expected_updated_at:r.updated_at,p_status:status,p_feedback:feedback.trim()});if(alive.current)setRefresh(n=>n+1);}
  catch{if(alive.current)setError("Update not confirmed. Refresh to check whether the request changed.");}
  finally{pending.current=false;if(alive.current)setSaving(false);}
 }
 return <section className="rounded-2xl bg-white border p-5 space-y-4">
 <header className="flex flex-wrap justify-between gap-3"><div><p className="text-xs uppercase tracking-widest text-slate-500">Joint X / Manufacturing</p><h2 className="text-xl font-semibold mt-1">Merchant manufacturing enquiries</h2><p className="text-sm text-slate-500 mt-1">Latest 100 submitted enquiries · open first · finance-controlled quotation drafts</p></div><Button variant="outline" disabled={loading||saving} onClick={()=>setRefresh(n=>n+1)}>Refresh</Button></header>
 <label className="block text-sm">Filter<select className="ml-2 rounded-lg border p-2" value={filter} disabled={saving} onChange={e=>{setFilter(e.target.value);setSelected(null);setFeedback("");}}>{["open","new","reviewing","needs_information","closed","all"].map(x=><option key={x} value={x}>{label(x)}</option>)}</select></label>
 {error&&<p role="alert" className="text-sm text-red-700">{error}</p>}
 {loading?<p role="status" className="text-sm">Loading enquiries…</p>:visible.length===0&&!error?<p className="text-sm text-slate-500">No matching enquiries.</p>:<div className="grid gap-2">{visible.map(x=><button type="button" key={x.id} disabled={saving} aria-pressed={selected===x.id} className={"rounded-xl border p-3 text-left "+(selected===x.id?"bg-violet-50 border-violet-300":"hover:bg-slate-50")} onClick={()=>{setSelected(x.id);setFeedback("");setError("");}}><p className="font-medium break-words">{x.snapshot?.brand_name||"Unnamed brand"} · {x.snapshot?.product_name}</p><p className="mt-1 text-xs text-slate-500">{x.quantity} units · {label(x.status)} · {label(x.snapshot?.source_kind||'brand_draft')}{x.draft_revision?' · revision '+x.draft_revision:''}</p></button>)}</div>}
 {r&&<div className="rounded-xl border p-4 space-y-3">
 <h3 className="font-semibold">Manufacturing brief</h3><p className="text-sm font-medium">Source: {label(s?.source_kind||"brand_draft")}</p>{s?.saved_product_id&&<div className="rounded-lg bg-violet-50 p-3 text-xs break-all"><p>Accounts product: {s.saved_product_id}</p><p>Saved revision {s.saved_product_revision} · {label(s.saved_product_status)}</p><p>Recheck the original product and artwork readiness before quoting.</p></div>}<p className="text-xs break-all">Request: {r.id} · Client: {r.client_id}</p>
 <p className="text-sm">Quantity: {r.quantity} · Deadline: {r.deadline||"Not specified"}</p>
 <p className="text-sm break-words">SKU: {s?.sku||"Not specified"}</p><p className="text-sm whitespace-pre-wrap break-words">{s?.description}</p>
 <div className="rounded-lg bg-slate-50 p-3 text-sm space-y-1 break-words"><p>Blank reference: {m?.blankId||"Not selected"}</p><p>Print options: {(m?.printIds||[]).join(", ")||"None selected"}</p><p>Add-ons: {(m?.addonIds||[]).join(", ")||"None selected"}</p><p>Artwork: {label(m?.artworkStatus)||"Check original product / brief"}</p>{[["Material",m?.garmentMaterial],["GSM",m?.garmentGsm],["Fit",m?.fit],["Colour",m?.garmentColor],["Method",m?.printMethod],["Placement",m?.placement],["Print size",m?.printSize],["Print locations",m?.printLocations]].filter(([,v])=>v!=null&&v!=="").map(([k,v])=><p key={k}>{k}: {v}</p>)}{m?.printNames?.length>0&&<p>Print selections: {m.printNames.join(", ")}</p>}{m?.addonNames?.length>0&&<p>Add-on selections: {m.addonNames.join(", ")}</p>}<p className="whitespace-pre-wrap">{m?.notes}</p></div>
 <div><p className="text-sm font-medium">Available variants (not ordered quantity split)</p>{Array.isArray(s?.available_variants)&&<p className="text-xs break-words">{s.available_variants.map(v=>typeof v==="string"?v:JSON.stringify(v)).join(", ")}</p>}{Array.isArray(s?.available_sizes)&&<p className="text-xs">Catalogue sizes: {s.available_sizes.join(", ")}</p>}{(s?.variants||[]).map(v=><p key={v.id} className="text-xs break-words">{v.size} {v.colour} · {v.sku||"No SKU"}</p>)}</div>
 <p className="text-sm font-medium">Merchant requirements</p><p className="text-sm whitespace-pre-wrap break-words">{r.notes||"None supplied"}</p>
 {r.feedback&&<p className="rounded-lg bg-slate-50 p-3 text-sm whitespace-pre-wrap break-words">Latest feedback: {r.feedback}</p>}
 {r.status!=="closed"&&<><label className="block text-sm font-medium">Feedback visible to merchant<textarea rows={4} maxLength={1500} disabled={saving} value={feedback} onChange={e=>setFeedback(e.target.value)} className="mt-2 w-full rounded-lg border p-3"/></label><div className="flex flex-wrap gap-2">{[["reviewing","Mark reviewing"],["needs_information","Request information"],["closed","Close enquiry"]].map(([status,name])=><Button variant="outline" key={status} disabled={saving||!feedback.trim()} onClick={()=>update(status)}>{name}</Button>)}</div></>}
 <BrandsProductionConfiguration key={r.id+":"+r.updated_at} token={token} request={r}/><BrandsManufacturingQuote key={r.id+":"+r.updated_at} token={token} request={r}/><p className="text-xs text-slate-500">Validate catalogue references, quantities and artwork before preparing a quotation. No automatic order creation.</p></div>}
 </section>;
}
