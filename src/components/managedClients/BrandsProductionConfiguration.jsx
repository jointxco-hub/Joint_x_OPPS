import {useEffect,useRef,useState} from "react";
import {Button} from "@/components/ui/button";
const scopes=[["blank_only","Blank garment only"],["garment_and_print","Garment and printing"],["print_only","Print only"],["garment_and_embroidery","Garment and embroidery"],["embroidery_only","Embroidery only"],["custom","Custom manufacturing"],["saved_configuration","Existing Accounts configuration"]];
const blank=()=>({size:"",colour:"",quantity:""});
async function rpc(token,name,body,signal){
 const r=await fetch(import.meta.env.VITE_SUPABASE_URL+"/rest/v1/rpc/"+name,{method:"POST",cache:"no-store",signal,headers:{apikey:import.meta.env.VITE_SUPABASE_ANON_KEY,Authorization:"Bearer "+token,"Content-Type":"application/json"},body:JSON.stringify(body)});
 if(!r.ok)throw Error("Configuration request failed");return r.json();
}
function InventoryMapping({token,request,revision}){
 const [data,setData]=useState(null),[product,setProduct]=useState(""),[ids,setIds]=useState([]),[notes,setNotes]=useState(""),[refresh,setRefresh]=useState(0),[busy,setBusy]=useState(false),[error,setError]=useState("");
 const pending=useRef(false),alive=useRef(false);
 useEffect(()=>{alive.current=true;return()=>{alive.current=false;};},[]);
 function hydrate(d){setData(d);setProduct(d.inventory_product_id||"");setIds(d.quantities.map((_,i)=>d.mapping[i]?.variant_id||""));setNotes(d.justification||"");}
 useEffect(()=>{
 const controller=new AbortController();setData(null);setError("");
 rpc(token,"admin_get_brands_inventory_mapping",{p_request_id:request.id},controller.signal).then(d=>{if(!Array.isArray(d?.quantities)||!Array.isArray(d?.candidates)||!Array.isArray(d?.mapping))throw Error("Invalid mapping");if(!controller.signal.aborted)hydrate(d);}).catch(()=>{if(!controller.signal.aborted)setError("Inventory mapping unavailable. Refresh to retry.");});
 return()=>controller.abort();
 },[token,request.id,request.updated_at,revision,refresh]);
 const products=Array.from(new Map((data?.candidates||[]).map(v=>[v.inventory_product_id,v.product_name])));
 const norm=s=>String(s||"").trim().toLowerCase();
 const options=r=>(data?.candidates||[]).filter(v=>v.inventory_product_id===product&&[v.size_name,v.size_code].some(x=>norm(x)===norm(r.size))&&[v.colour_name,v.colour_code].some(x=>norm(x)===norm(r.colour)));
 const source=request.snapshot?.source_kind;
 const supported=["catalogue","saved"].includes(source)&&["blank_only","garment_and_print","garment_and_embroidery","saved_configuration"].includes(data?.scope);
 const valid=Boolean(supported&&data&&!data.locked&&data.configuration_revision===revision&&product&&notes.trim().length>=10&&data.quantities.length&&data.quantities.every((r,i)=>options(r).some(v=>v.id===ids[i]))&&new Set(ids).size===ids.length);
 async function save(){
 if(!valid||pending.current||!window.confirm("Confirm this product and exact variants match the manufacturing brief? No stock will be reserved."))return;
 pending.current=true;setBusy(true);setError("");
 try{const d=await rpc(token,"admin_save_brands_inventory_mapping",{p_request_id:request.id,p_configuration_revision:data.configuration_revision,p_expected_mapping_revision:data.mapping_revision,p_inventory_product_id:product,p_variant_ids:ids,p_justification:notes.trim()});if(!Array.isArray(d?.mapping))throw Error("Unconfirmed");if(alive.current)hydrate(d);}
 catch{if(alive.current)setError("Mapping not confirmed. Verify the product, saved configuration and variant selections, then refresh.");}
 finally{pending.current=false;if(alive.current)setBusy(false);}
 }
 return <section className="rounded-xl border p-4 space-y-3"><div className="flex flex-wrap justify-between gap-2"><div><h4 className="font-semibold">Inventory variant mapping</h4><p className="text-xs text-slate-500">Staff-confirmed product match · no stock allocation</p></div><Button type="button" variant="outline" disabled={busy} onClick={()=>{if(window.confirm("Reload inventory mapping? Unsaved selections will be discarded."))setRefresh(n=>n+1);}}>Refresh mapping</Button></div>
 {error&&<p role="alert" className="text-sm text-red-700">{error}</p>}
 {!data?<p className="text-sm text-slate-500">{error?"Unavailable":"Checking inventory…"}</p>:!supported?<p className="text-sm text-slate-500">This manufacturing route requires separate component or custom sourcing review.</p>:<><p className="text-xs">Configuration revision {data.configuration_revision} · Mapping revision {data.mapping_revision||"None"} · {data.mapping_current?"Variant references current":"Not yet mapped or references changed"}</p>
 <fieldset disabled={busy||data.locked} className="space-y-3"><label className="block text-sm">Confirm equivalent inventory product<select value={product} onChange={e=>{setProduct(e.target.value);setIds(data.quantities.map(()=>""));}} className="mt-1 w-full rounded-lg border p-2"><option value="">Choose real inventory product</option>{products.map(([id,name])=><option key={id} value={id}>{name}</option>)}</select></label>
 {data.quantities.map((r,i)=><label key={i} className="block text-sm">{r.size} / {r.colour} · {r.quantity} units<select value={ids[i]||""} onChange={e=>setIds(old=>old.map((v,j)=>i===j?e.target.value:v))} className="mt-1 w-full rounded-lg border p-2"><option value="">Select exact variant</option>{options(r).map(v=><option key={v.id} value={v.id}>{v.size_name} / {v.colour_name} · {v.sku}</option>)}</select>{!options(r).length&&product&&<span className="text-xs text-amber-800">No exact active variant in the returned candidates.</span>}</label>)}
 <label className="block text-sm">Product match evidence<textarea maxLength={1000} rows={3} value={notes} onChange={e=>setNotes(e.target.value)} placeholder="Confirm model, fabric, GSM, fit and supplier/product equivalence" className="mt-1 w-full rounded-lg border p-2"/></label></fieldset>
 {!data.locked&&<Button type="button" disabled={!valid||busy} onClick={save}>{busy?"Saving…":"Save inventory mapping"}</Button>}
 {data.mapping.length>0&&<div className="text-xs space-y-1">{data.mapping.map((r,i)=><p key={i}>{r.size} / {r.colour} · {r.quantity} · {r.sku}</p>)}</div>}
 {data.binding&&<p className="rounded-lg bg-slate-50 p-3 text-xs">Quote binding: {data.binding.accepted_revision_matches?"Accepted revision matches":data.binding.current_revision_matches?"Initial revision matches; acceptance not confirmed":"Quote revision changed — review required"}. No production authorisation.</p>}
 <p className="text-xs text-slate-500">Up to 500 active candidates. A mapping confirms identity, not stock availability, approved artwork or purchasing.</p></>}
 </section>;
}

export default function BrandsProductionConfiguration({token,request}){
 const [saved,setSaved]=useState(null),[scope,setScope]=useState(""),[rows,setRows]=useState([blank()]),[notes,setNotes]=useState(""),[error,setError]=useState(""),[refresh,setRefresh]=useState(0),[busy,setBusy]=useState(false);
 const alive=useRef(false),pending=useRef(false);
 const source=request.snapshot?.source_kind||"brand_draft";
 const allowed=scopes.filter(([id])=>source==="custom"?id==="custom":source==="saved"?["saved_configuration","blank_only"].includes(id):id!=="saved_configuration"&&(id!=="blank_only"||source==="catalogue"));
 useEffect(()=>{alive.current=true;return()=>{alive.current=false;};},[]);
 function hydrate(d){setSaved(d);setScope(d.scope||"");setRows(d.quantities.length?d.quantities.map(r=>({...r,quantity:String(r.quantity)})):[blank()]);setNotes(d.notes||"");}
 useEffect(()=>{
 const controller=new AbortController();setSaved(null);setError("");
 rpc(token,"admin_get_brands_manufacturing_configuration",{p_request_id:request.id},controller.signal).then(d=>{if(!Array.isArray(d?.quantities))throw Error("Invalid config");if(!controller.signal.aborted)hydrate(d);}).catch(()=>{if(!controller.signal.aborted)setError("Could not load production configuration.");});
 return()=>controller.abort();
 },[token,request.id,request.updated_at,refresh]);
 const sum=rows.reduce((n,r)=>n+(/^[1-9][0-9]{0,4}$/.test(r.quantity)?Number(r.quantity):0),0);
 const valid=Boolean(saved&&!saved.locked&&!busy&&allowed.some(([id])=>id===scope)&&rows.every(r=>r.size.trim()&&r.colour.trim()&&/^[1-9][0-9]{0,4}$/.test(r.quantity)&&Number(r.quantity)<=10000)&&sum===request.quantity&&(scope==="blank_only"||notes.trim().length>=10));
 function field(index,key,value){setRows(old=>old.map((r,i)=>i===index?{...r,[key]:value}:r));}
 async function save(e){
 e.preventDefault();if(!valid||pending.current)return;
 pending.current=true;setBusy(true);setError("");
 try{const d=await rpc(token,"admin_save_brands_manufacturing_configuration",{p_request_id:request.id,p_expected_revision:saved.revision,p_scope:scope,p_quantities:rows.map(r=>({size:r.size.trim(),colour:r.colour.trim(),quantity:Number(r.quantity)})),p_notes:notes.trim()});if(!Array.isArray(d?.quantities))throw Error("Unconfirmed");if(alive.current)hydrate(d);}
 catch{if(alive.current)setError("Could not confirm save. Check duplicate rows, scope, quantity and source, or refresh to check for a newer revision or quote.");}
 finally{pending.current=false;if(alive.current)setBusy(false);}
 }
 return <section className="rounded-xl border bg-white p-4 space-y-4"><header className="flex flex-wrap items-center justify-between gap-2"><div><h3 className="font-semibold">Production configuration</h3><p className="text-xs text-slate-500">Preparation only · no inventory allocation or release</p></div><Button type="button" variant="outline" disabled={busy} onClick={()=>{if(window.confirm("Reload saved configuration? Unsaved entries will be discarded."))setRefresh(n=>n+1);}}>Refresh</Button></header>
 {error&&<p role="alert" className="text-sm text-red-700">{error}</p>}
 {!saved?<p className="text-sm text-slate-500">{error?"Configuration unavailable":"Loading configuration…"}</p>:<form onSubmit={save} className="space-y-3">
 <p className="text-sm">Saved revision: {saved.revision||"None"} · {saved.locked?"Locked — prepare while reviewing, before quote creation":"Editable"}</p>
 <fieldset disabled={busy||saved.locked} className="space-y-3"><label className="block text-sm font-medium">Manufacturing scope<select required value={scope} onChange={e=>setScope(e.target.value)} className="mt-1 w-full rounded-lg border p-3"><option value="">Choose scope</option>{allowed.map(([id,label])=><option key={id} value={id}>{label}</option>)}</select></label>
 {scope==="blank_only"&&<p className="rounded-lg bg-emerald-50 p-3 text-xs text-emerald-900">No print or artwork configuration is required for genuine blank-only scope. Exact inventory variants still require verification.</p>}
 <p className="text-sm font-medium">Size and colour quantities</p>
 {rows.map((r,i)=><div key={i} className="grid grid-cols-[1fr_1fr_80px_auto] items-end gap-2"><label className="text-xs">Size<input required maxLength={60} value={r.size} onChange={e=>field(i,"size",e.target.value)} className="mt-1 w-full rounded border p-2"/></label><label className="text-xs">Colour<input required maxLength={60} value={r.colour} onChange={e=>field(i,"colour",e.target.value)} className="mt-1 w-full rounded border p-2"/></label><label className="text-xs">Qty<input required type="number" min="1" max="10000" step="1" value={r.quantity} onChange={e=>field(i,"quantity",e.target.value)} className="mt-1 w-full rounded border p-2"/></label><Button type="button" variant="outline" size="sm" disabled={rows.length===1} onClick={()=>setRows(old=>old.filter((_,j)=>i!==j))}>Remove</Button></div>)}
 <Button type="button" variant="outline" disabled={rows.length>=100} onClick={()=>setRows(old=>[...old,blank()])}>Add size / colour</Button>
 <label className="block text-sm font-medium">Production instructions<textarea maxLength={1500} rows={3} value={notes} onChange={e=>setNotes(e.target.value)} placeholder="Confirm garment, sourcing, treatment, placement and specifications" className="mt-1 w-full rounded border p-3"/></label></fieldset>
 <div className="rounded-lg bg-slate-50 p-3 flex justify-between text-sm"><span>Allocated / enquiry quantity</span><strong className={sum===request.quantity?"text-emerald-700":"text-amber-800"}>{sum} / {request.quantity}</strong></div>
 {!saved.locked&&<Button type="submit" disabled={!valid}>{busy?"Saving…":"Save configuration revision"}</Button>}
 <p className="text-xs text-slate-500">Quantity validation is not stock verification. Save before creating the quotation; later changes require a new commercial review. Exact variant mapping, approved artwork and release checks are separate.</p></form>}
 {saved?.revision>0&&<InventoryMapping key={request.id+":"+saved.revision} token={token} request={request} revision={saved.revision}/>}
 </section>;
}
