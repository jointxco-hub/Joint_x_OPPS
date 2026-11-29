import {useEffect,useRef,useState} from "react";
import {Button} from "@/components/ui/button";
const cents=v=>/^\d{1,6}(\.\d{1,2})?$/.test(v.trim())?Math.round(Number(v)*100):null;
const money=c=>new Intl.NumberFormat("en-ZA",{style:"currency",currency:"ZAR"}).format(c/100);
async function rpc(token,name,body,signal){
 const response=await fetch(import.meta.env.VITE_SUPABASE_URL+"/rest/v1/rpc/"+name,{method:"POST",cache:"no-store",signal,headers:{apikey:import.meta.env.VITE_SUPABASE_ANON_KEY,Authorization:"Bearer "+token,"Content-Type":"application/json"},body:JSON.stringify(body)});
 if(!response.ok)throw Error("Quote request unavailable");
 return response.json();
}
export default function BrandsManufacturingQuote({token,request}){
 const [state,setState]=useState("loading"),[quote,setQuote]=useState(null),[refresh,setRefresh]=useState(0),[error,setError]=useState("");
 const [unit,setUnit]=useState(""),[setup,setSetup]=useState("0"),[sample,setSample]=useState("0"),[shipping,setShipping]=useState("0"),[tax,setTax]=useState(""),[validUntil,setValidUntil]=useState(""),[terms,setTerms]=useState("");
 const [cost,setCost]=useState(""),[retail,setRetail]=useState("");
 const [confirmed,setConfirmed]=useState(false),[saving,setSaving]=useState(false);
 const pending=useRef(false),alive=useRef(false);
 useEffect(()=>{alive.current=true;return()=>{alive.current=false;};},[]);
 useEffect(()=>{
 const controller=new AbortController();setState("loading");setQuote(null);
 rpc(token,"admin_get_brands_manufacturing_quote",{p_request_id:request.id},controller.signal).then(data=>{if(!controller.signal.aborted){setQuote(data);setState("ready");}}).catch(()=>{if(!controller.signal.aborted)setState("error");});
 return()=>controller.abort();
 },[token,request.id,refresh]);
 const values=[unit,setup,sample,shipping,tax].map(cents),[u,a,b,s,t]=values;
 const amounts=values.every(v=>v!==null&&v>=0)&&u>0&&values.slice(0,4).every(v=>v<=10000000)&&t<=10000;
 const subtotal=amounts?u*request.quantity+a+b+s:0;
 const total=amounts?subtotal+[u*request.quantity,a,b,s].reduce((n,line)=>n+Math.round(line*t/10000),0):0;
 const cc=cents(cost),rr=cents(retail);
 const valid=state==="ready"&&!quote&&request.status==="reviewing"&&amounts&&validUntil&&terms.trim()&&confirmed&&!saving;
 async function submit(e){
 e.preventDefault();if(!valid||pending.current)return;
 if(!window.confirm("Create one unpublished OPPS draft quotation? No invoice, payment request or order will be created."))return;
 pending.current=true;setSaving(true);setError("");
 try{
 const result=await rpc(token,"admin_create_brands_manufacturing_quote",{p_request_id:request.id,p_expected_updated_at:request.updated_at,p_unit_cents:u,p_setup_cents:a,p_sample_cents:b,p_shipping_cents:s,p_tax_basis_points:t,p_valid_until:validUntil,p_terms:terms.trim()});
 if(!result?.quote_id)throw Error("Unconfirmed");
 if(alive.current)setRefresh(n=>n+1);
 }catch{if(alive.current)setError("Creation not confirmed. Refresh the quote status before retrying; the server prevents duplicate quotations.");}
 finally{pending.current=false;if(alive.current)setSaving(false);}
 }
 return <section className="rounded-xl border border-violet-200 bg-violet-50/40 p-4 space-y-4">
 <header className="flex flex-wrap items-center justify-between gap-2"><div><p className="text-xs uppercase tracking-wider text-slate-500">Finance / OPPS quotations</p><h3 className="font-semibold mt-1">Manufacturing quotation</h3></div><Button type="button" variant="outline" disabled={saving} onClick={()=>setRefresh(n=>n+1)}>Refresh quote status</Button></header>
 {state==="loading"?<p role="status" className="text-sm">Checking quote link…</p>:state==="error"?<p role="alert" className="text-sm text-slate-600">Quotation access unavailable. Authorised finance staff only.</p>:quote?<div className="rounded-lg bg-white border p-3"><p className="font-medium">{quote.quote_number} · {quote.status}</p><p className="text-sm mt-1">{money(Math.round(Number(quote.total)*100))}</p><p className="text-xs mt-2 break-all">Quote ID: {quote.quote_id}</p><p className="text-xs mt-2 text-slate-500">Continue in the existing OPPS quotations workspace. This enquiry cannot create a second quote.</p></div>:request.status!=="reviewing"?<p className="text-sm">Mark this enquiry reviewing before creating its draft quotation.</p>:<form onSubmit={submit} className="space-y-3">
 <p className="text-sm">Quantity: {request.quantity}. Enter staff-confirmed selling rates in ZAR, before tax.</p>
 <fieldset disabled={saving} className="grid gap-3 sm:grid-cols-2">{[["Unit manufacturing rate",unit,setUnit],["Once-off setup",setup,setSetup],["Sampling fee",sample,setSample],["Shipping",shipping,setShipping],["Tax percentage (explicit)",tax,setTax]].map(([label,value,setter])=><label key={label} className="text-sm font-medium">{label}<input required type="text" inputMode="decimal" value={value} onChange={e=>{setter(e.target.value);setConfirmed(false);}} className="mt-1 w-full rounded-lg border p-2"/></label>)}<label className="text-sm font-medium">Valid until<input type="date" required value={validUntil} onChange={e=>setValidUntil(e.target.value)} className="mt-1 w-full rounded-lg border p-2"/></label></fieldset>
 <label className="block text-sm font-medium">Quotation terms and scope<textarea required maxLength={1500} rows={4} value={terms} disabled={saving} onChange={e=>{setTerms(e.target.value);setConfirmed(false);}} placeholder="Confirm garment, decoration, size split, pricing basis and lead time." className="mt-1 w-full rounded-lg border p-3"/></label>
 <div className="rounded-lg bg-white border p-3"><p className="text-xs text-slate-500">Estimated draft totals</p><p className="text-sm mt-2">Subtotal: {amounts?money(subtotal):"Enter rates and tax"}</p><p className="text-lg font-semibold">{amounts?money(total):"—"}</p></div>
 <div className="rounded-lg bg-white border p-3 space-y-2"><p className="text-sm font-medium">Internal planning calculator (not saved or sent)</p><div className="grid gap-2 sm:grid-cols-2"><label className="text-xs">Joint X estimated cost/unit<input value={cost} onChange={e=>setCost(e.target.value)} inputMode="decimal" className="mt-1 w-full rounded border p-2"/></label><label className="text-xs">Merchant intended retail/unit (before tax)<input value={retail} onChange={e=>setRetail(e.target.value)} inputMode="decimal" className="mt-1 w-full rounded border p-2"/></label></div>{amounts&&cc!==null&&<p className="text-xs">Joint X estimated unit gross profit: {money(u-cc)} · {((u-cc)/u*100).toFixed(1)}%</p>}{amounts&&rr!==null&&rr>0&&<p className="text-xs">Merchant estimated unit gross profit: {money(rr-u)} · {((rr-u)/rr*100).toFixed(1)}%</p>}<p className="text-xs text-slate-500">Unit-only estimates before setup, sampling, shipping, payment fees and tax.</p></div>
 <label className="flex gap-2 text-sm"><input type="checkbox" checked={confirmed} disabled={saving} onChange={e=>setConfirmed(e.target.checked)}/>I have reviewed current specifications, options, availability and commercial rates. This is a draft only.</label>
 <Button type="submit" disabled={!valid}>{saving?"Creating…":"Create OPPS draft quotation"}</Button>
 </form>}
 {error&&<p role="alert" className="text-sm text-red-700">{error}</p>}
 </section>;
}
