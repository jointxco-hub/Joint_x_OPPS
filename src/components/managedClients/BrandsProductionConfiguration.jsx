import {useEffect,useRef,useState} from "react";
import {Button} from "@/components/ui/button";
const scopes=[["blank_only","Blank garment only"],["garment_and_print","Garment and printing"],["print_only","Print only"],["garment_and_embroidery","Garment and embroidery"],["embroidery_only","Embroidery only"],["custom","Custom manufacturing"],["saved_configuration","Existing Accounts configuration"]];
const blank=()=>({size:"",colour:"",quantity:""});
async function rpc(token,name,body,signal){
 const r=await fetch(import.meta.env.VITE_SUPABASE_URL+"/rest/v1/rpc/"+name,{method:"POST",cache:"no-store",signal,headers:{apikey:import.meta.env.VITE_SUPABASE_ANON_KEY,Authorization:"Bearer "+token,"Content-Type":"application/json"},body:JSON.stringify(body)});
 if(!r.ok)throw Error("Configuration request failed");return r.json();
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
 </section>;
}
