// Read-only production evidence. No release, picking, inspection or packing authority.
export function buildProductionBrief(row,data,timeline){
 const list=v=>Array.isArray(v)?v:[];
 const str=v=>typeof v==="string"&&v.trim().length>0;
 const pos=v=>Number.isSafeInteger(v)&&v>0;
 const key=r=>JSON.stringify([r.size.trim().toLowerCase(),r.colour.trim().toLowerCase()]);
 const good=r=>r&&str(r.size)&&str(r.colour)&&pos(r.quantity);
 const c=data?.configuration,m=data?.mapping,b=data?.billing,s=data?.stock;
 const q=list(c?.quantities),map=list(m?.mapping),stock=list(s?.rows),binding=m?.binding;
 const validQuantities=!!c&&pos(c.revision)&&q.length>0&&q.every(good)&&new Set(q.map(key)).size===q.length&&pos(row?.quantity)&&c.request_quantity===row.quantity&&q.reduce((sum,r)=>sum+r.quantity,0)===row.quantity;
 const mapQuantities=list(m?.quantities);
 const sameSplit=validQuantities&&mapQuantities.length===q.length&&mapQuantities.every(good)&&new Set(mapQuantities.map(key)).size===q.length&&q.every(r=>mapQuantities.some(x=>key(x)===key(r)&&x.quantity===r.quantity));
 const exactMap=sameSplit&&m?.mapping_current===true&&m.configuration_revision===c.revision&&m.scope===c.scope&&pos(m.mapping_revision)&&map.length===q.length&&map.every(r=>good(r)&&str(r.variant_id)&&str(r.sku))&&new Set(map.map(r=>r.variant_id)).size===map.length&&new Set(map.map(key)).size===map.length&&q.every(r=>map.some(x=>key(x)===key(r)&&x.quantity===r.quantity));
 const accepted=exactMap&&!timeline?.inconsistent&&["accepted","converted"].includes(b?.quote_status)&&str(b?.accepted_revision_id)&&binding?.quote_revision_id===b.accepted_revision_id&&binding?.accepted_revision_matches===true&&binding?.current_revision_matches===true&&binding.configuration_revision===c.revision&&binding.mapping_revision===m.mapping_revision;
 const blankScope=c?.scope==="blank_only";
 const raw=row?.snapshot?.manufacturing||{};
 const nonblank= list(raw.printIds).length>0||list(raw.addonIds).length>0||list(raw.printNames).length>0||list(raw.addonNames).length>0||str(raw.printMethod)||str(raw.placement)||str(raw.printSize)||str(raw.printLocations);
 const blankReview=accepted&&blankScope&&!nonblank;
 const linked=timeline?.stages?.find(x=>x.key==="order")?.state==="confirmed";
 const stockMatches=exactMap&&!!s&&Array.isArray(s.blockers)&&s.blockers.length===0&&stock.length===map.length&&new Set(stock.map(r=>r?.variant_id)).size===stock.length&&map.every(r=>stock.some(x=>x?.variant_id===r.variant_id&&x.required_qty===r.quantity));
 const reserved=stockMatches&&!timeline?.inconsistent&&linked&&timeline?.stages?.find(x=>x.key==="allocation")?.state==="confirmed"&&s.order_id===data?.payment?.order_id&&stock.every(x=>x.status==="reserved"&&x.own_reserved_qty===x.required_qty);
 let state="configuration_unavailable";
 if(row?.status==="closed")state="closed";
 else if(timeline?.inconsistent)state="reconcile";
 else if(!validQuantities)state="configuration_review";
 else if(!exactMap)state="mapping_review";
 else if(!accepted)state="acceptance_review";
 else if(!blankReview)state="artwork_review";
 else if(!linked)state="awaiting_order";
 else if(!reserved)state="materials_review";
 else state="reviewed_not_released";
 return {state,validQuantities,exactMap,accepted,blankReview,reserved,stockMatches,scope:c?.scope??null,revision:c?.revision??null,mappingRevision:m?.mapping_revision??null,quantities:validQuantities?q:[],lines:exactMap?map.map(r=>({variantId:r.variant_id,sku:r.sku,size:r.size,colour:r.colour,quantity:r.quantity,reservedQty:stockMatches?stock.find(x=>x.variant_id===r.variant_id)?.own_reserved_qty??null:null})):[],actionsEnabled:false};
}
