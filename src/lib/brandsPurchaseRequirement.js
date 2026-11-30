// Read-only purchase estimate. Does not reserve stock, validate a live supplier quote, or create a PO.
export function buildPurchaseRequirement(report, selectedSupplier, selections={}) {
 const result={state:"unavailable",lines:[],suppliers:[],subtotalCents:null,actionsEnabled:false};
 const id=v=>typeof v==="string"&&v.trim().length>0;
 if(!report||!Array.isArray(report.rows)||!Array.isArray(report.blockers)||report.release_enabled!==false)return result;
 if(report.blockers.length)return {...result,state:"review"};
 if(!report.rows.length)return {...result,state:"unverified"};
 const seen=new Set();
 for(const r of report.rows){
  if(!id(r?.variant_id)||seen.has(r.variant_id)||!Number.isSafeInteger(r.required_qty)||r.required_qty<=0||!Number.isSafeInteger(r.own_reserved_qty)||r.own_reserved_qty<0||r.own_reserved_qty>r.required_qty||!Number.isSafeInteger(r.available_qty)||r.available_qty<0||!Number.isSafeInteger(r.shortage_qty)||r.shortage_qty!==Math.max(0,r.required_qty-r.own_reserved_qty-r.available_qty)||!["purchase_review","stock_available","reserved"].includes(r.status)||(r.shortage_qty>0)!==(r.status==="purchase_review"))return {...result,state:"unverified"};
  seen.add(r.variant_id);
  if(r.shortage_qty===0)continue;
  const candidates=(Array.isArray(r.supplier_candidates)?r.supplier_candidates:[]).filter(c=>id(c?.supplier_id)&&id(c.supplier_variant_id)&&id(c.supplier_sku)&&c.currency_code==="ZAR"&&typeof c.unit_cost==="number"&&Number.isFinite(c.unit_cost)&&c.unit_cost>0&&Math.abs(c.unit_cost*100-Math.round(c.unit_cost*100))<0.000001&&Number.isSafeInteger(Math.round(c.unit_cost*100)));
  const counts=new Map();for(const c of candidates)counts.set(c.supplier_variant_id,(counts.get(c.supplier_variant_id)||0)+1);
  result.lines.push({variantId:r.variant_id,sku:r.sku,size:r.size,colour:r.colour,quantity:r.shortage_qty,candidates:candidates.filter(c=>counts.get(c.supplier_variant_id)===1)});
 }
 if(!result.lines.length)return {...result,state:"covered"};
 const suppliers=new Map();
 for(const line of result.lines)for(const c of line.candidates)if(!suppliers.has(c.supplier_id))suppliers.set(c.supplier_id,{id:c.supplier_id,name:c.supplier_name||c.supplier_id});
 result.suppliers=[...suppliers.values()].filter(s=>result.lines.every(l=>l.candidates.some(c=>c.supplier_id===s.id)));
 if(!result.suppliers.length)return {...result,state:"no_single_supplier"};
 if(!result.suppliers.some(s=>s.id===selectedSupplier))return {...result,state:"select_supplier"};
 let total=0,complete=true;
 result.lines=result.lines.map(l=>{
  const options=l.candidates.filter(c=>c.supplier_id===selectedSupplier);
  const selected=options.find(c=>c.supplier_variant_id===selections[l.variantId])||(!selections[l.variantId]&&options.length===1?options[0]:null);
  const cents=selected?Math.round(selected.unit_cost*100)*l.quantity:null;
  if(cents===null||!Number.isSafeInteger(cents)||!Number.isSafeInteger(total+cents))complete=false;else total+=cents;
  return {...l,options,selected,lineCents:cents};
 });
 return {...result,state:complete?"estimate":"select_variants",subtotalCents:complete?total:null};
}
