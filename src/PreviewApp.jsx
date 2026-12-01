import {ProductionForm,defaults} from './operations/Production';
import React,{useState,useCallback} from 'react';
import {HashRouter,NavLink,Routes,Route,useLocation,Link,useNavigate} from 'react-router-dom';
import {LayoutDashboard,ShoppingBag,Clock,ShoppingCart,Package,Factory,Wallet,ChartNoAxesCombined,Settings,Plus,ArrowUpRight,ArrowRight,Menu,ChevronDown,CalendarDays,Search,TriangleAlert,Users,Truck,PanelLeftClose,Layers,Check,Info,X,MoreHorizontal,Eye,ExternalLink,RotateCcw} from 'lucide-react';
import {ResponsiveContainer,AreaChart,Area,XAxis,YAxis,CartesianGrid,Tooltip,BarChart,Bar} from 'recharts';
import {Button,Card,Badge,SectionTitle,StatCard,Table,EmptyState,Dialog,Field,Brick,money,number} from './components';
import {products,sales,purchases,expenses,production,weekly,monthly,previewDate} from './sampleData';
import './styles.css';
import Reports from './operations/Reports';
import {sampleReportSnapshot} from './sampleReports';
import {filterPendingSales,getPaidAmount,getPaymentStatus,getRemainingAmount,summarizePendingSales} from './operations/pendingSalesHelpers';
const navigation=[['Dashboard','/',LayoutDashboard],['Sales','/sales',ShoppingBag],['Pending Sales','/pending-sales',Clock],['Purchases','/purchases',ShoppingCart],['Stock','/stock',Package],['Production','/production',Factory],['Expenses','/expenses',Wallet],['Reports','/reports',ChartNoAxesCombined],['Settings','/settings',Settings]];
const bottomNavPages=[['Dashboard','/',LayoutDashboard],['Sales','/sales',ShoppingBag],['Production','/production',Factory],['Stock','/stock',Package]];
const status=p=>p.stock===0?'Out of Stock':p.stock<=p.min?'Low Stock':'In Stock';
export default function PreviewApp(){
  const [mobile,setMobile]=useState(false);
  const [collapsed,setCollapsed]=useState(false);
  const [modal,setModal]=useState(null);
  const [empty,setEmpty]=useState(false);
  const [currency,setCurrency]=useState('INR');
  const location=useLocation();
  const title=navigation.find(n=>n[1]===location.pathname)?.[0]||'Dashboard';
  const fmt=n=>money(n,currency);
  const data=empty?[]:sales;
  const previewLoader=useCallback((from,to)=>sampleReportSnapshot(from,to,empty),[empty]);
  const isMoreActive=['/pending-sales','/purchases','/expenses','/reports','/settings'].includes(location.pathname);

  function getGreeting() {
    const hour = new Date().getHours();
    if (hour < 12) return 'Good Morning';
    if (hour < 17) return 'Good Afternoon';
    return 'Good Evening';
  }

  return (
    <div className={collapsed?'app collapsed':'app'}>
      {mobile && <button className="scrim" onClick={()=>setMobile(false)} aria-label="Close navigation" />}
      <aside className={mobile?'sidebar open':'sidebar'}>
        <div className="sidebar-brand-row">
          <Link className="brand" to="/" onClick={()=>setMobile(false)}>
            <span className="jm-logo"><img src="/jm-bricks-logo.png" alt="JM Bricks logo"/></span>
            <span className="brand-text">JM BRICKS<small>BUSINESS MANAGEMENT</small></span>
          </Link>
          <button className="icon-button mobile-close-btn" onClick={()=>setMobile(false)} aria-label="Close navigation">
            <X size={20}/>
          </button>
        </div>
        <div className="nav-caption">WORKSPACE</div>
        <nav>
          {navigation.map(([label,path,Icon],i)=>(
            <React.Fragment key={path}>
              {label==='Reports' && <div className="nav-divider"/>}
              <NavLink to={path} end onClick={()=>setMobile(false)} title={label}>
                <Icon size={20}/>
                <span>{label}</span>
                {label==='Stock'&&!empty&&<b>2</b>}
              </NavLink>
            </React.Fragment>
          ))}
        </nav>
        <div className="sidebar-bottom">
          <div className="profile">
            <div className="avatar">JM</div>
            <div className="brand-text">
              <strong>Business Owner</strong>
              <small>Demo Preview</small>
            </div>
            <button className="icon-button collapse-button" aria-label="Collapse sidebar" onClick={()=>setCollapsed(!collapsed)}>
              <PanelLeftClose size={18}/>
            </button>
          </div>
        </div>
      </aside>
      <div className="workspace">
        <header>
          <div className="header-left">
            <button className="icon-button mobile-menu" onClick={()=>setMobile(true)} aria-label="Open navigation"><Menu size={20}/></button>
            <span className="mobile-brand-icon" aria-hidden="true"><img src="/jm-bricks-logo.png" alt=""/></span>
            <div className="header-breadcrumb">
              <span className="header-business-name">JM BRICKS</span>
              <span className="header-breadcrumb-slash">/</span>
              <strong className="header-page-title">{title}</strong>
            </div>
          </div>
          <div className="header-right">
            <span className="preview-mode-badge"><Badge tone="neutral">Demo Preview Mode</Badge></span>
            <div className="avatar small">JM</div>
          </div>
        </header>
        <main>
          {title === 'Dashboard' ? (
            <div className="dashboard-content">
              <div className="dashboard-banner">
                <div className="dashboard-banner-left">
                  <div className="dashboard-greeting-eyebrow">
                    <span>{getGreeting()}</span>
                  </div>
                  <h1 className="dashboard-greeting-title">Welcome to JM BRICKS Business Management</h1>
                  <p className="dashboard-greeting-sub">Track daily production, sales, stock, and business expenses.</p>
                </div>
                <div className="dashboard-banner-right">
                  <div className="dashboard-date-badge">
                    <CalendarDays size={18} color="#176B48" />
                    <span>12 October 2026</span>
                  </div>
                  <Button variant="secondary" className="dashboard-refresh-btn" onClick={()=>setEmpty(!empty)}>
                    <span>{empty ? 'Show sample data' : 'View empty state'}</span>
                  </Button>
                </div>
              </div>

              <div className="quick-actions-bar">
                <span className="quick-actions-label">QUICK ACTIONS</span>
                <div className="quick-actions-btns">
                  <Button variant="primary" onClick={()=>setModal('New Sale')}>
                    <ShoppingBag size={16}/>
                    <span>New Sale</span>
                  </Button>
                  <Button variant="secondary" onClick={()=>setModal('New Purchase')}>
                    <ShoppingCart size={16}/>
                    <span>Purchase Raw Material</span>
                  </Button>
                  <Button variant="secondary" onClick={()=>setModal('Add Production')}>
                    <Factory size={16}/>
                    <span>Add Production</span>
                  </Button>
                  <Button variant="secondary" onClick={()=>setModal('Add Expense')}>
                    <Wallet size={16}/>
                    <span>Add Expense</span>
                  </Button>
                </div>
              </div>

              <div className="stats-grid">
                <StatCard label="Today's sales" value={fmt(data.filter(s=>s.date===previewDate).reduce((a,s)=>a+s.total,0))} icon={ShoppingBag} foot={`${empty?0:3} sales recorded today`} tone="green"/>
                <StatCard label="Today's expenses" value={fmt(empty?0:5450)} icon={Wallet} foot="Daily operating expenses" tone="neutral"/>
                <StatCard label="Available stock" value={number(empty?0:8700)} icon={Package} foot="Finished bricks across yard" tone="green"/>
                <StatCard label="Customers owe you" value={fmt(data.reduce((a,s)=>a+s.total-s.paid,0))} icon={Users} foot="Outstanding customer balances" tone="amber"/>
                <StatCard label="You owe suppliers" value={fmt(empty?0:6000)} icon={Truck} foot="Outstanding material payments" tone="neutral"/>
                <StatCard label="Stock alerts" value={empty?'0 products':'2 products'} icon={TriangleAlert} tone={empty?'green':'amber'} foot="Below minimum yard reserve"/>
              </div>

              <div className="dashboard-middle" style={{ marginTop: '24px' }}>
                <SalesChart empty={empty} fmt={fmt}/>
                <Card className="stock-overview">
                  <SectionTitle title="Stock Overview" subtitle="Ready for delivery" action={<Link className="icon-button" to="/stock" aria-label="Open stock"><ArrowUpRight size={19}/></Link>}/>
                  {empty ? (
                    <EmptyState title="Your stock starts here" description="Add your products in the next stage."/>
                  ) : (
                    <>
                      <div className="mini-bricks">
                        <Brick/>
                        <div><strong>8,700<span>bricks available</span></strong></div>
                      </div>
                      {products.map((p,i)=>(
                        <div className="stock-line" key={p.id}>
                          <div>
                            <span><i className={`stock-dot dot-${i}`}/>{p.name}</span>
                            <b>{number(p.stock)}</b>
                          </div>
                          <div className="stock-track">
                            <span className={`dot-${i}`} style={{width:`${p.stock/4800*100}%`}}/>
                          </div>
                        </div>
                      ))}
                      <Link className="text-link" to="/stock">Manage inventory <ArrowRight size={15}/></Link>
                    </>
                  )}
                </Card>
              </div>

              <div className="two-columns" style={{ marginTop: '20px' }}>
                <TransactionCard title="Recent Sales" to="/sales" rows={data.slice(0,3)} fmt={fmt} onRow={setModal}/>
                <TransactionCard title="Recent Purchases" to="/purchases" rows={empty?[]:purchases} fmt={fmt} onRow={setModal}/>
              </div>
            </div>
          ) : (
            <div className="page-header-block">
              <div>
                <span className="eyebrow">{title.toUpperCase()}</span>
                <h1>{title}</h1>
                <p>{descriptions[title]}</p>
              </div>
              <div className="date-chip">
                <CalendarDays size={16}/>
                <span>12 October 2026</span>
              </div>
            </div>
          )}

          <Routes>
            <Route path="/" element={null}/>
            <Route path="/stock" element={<Stock empty={empty} fmt={fmt} open={setModal}/>}/>
            <Route path="/pending-sales" element={<PreviewPendingSales empty={empty} fmt={fmt} open={setModal}/>}/>
            {['sales','purchases','production','expenses'].map(kind=>(
              <Route key={kind} path={`/${kind}`} element={<History kind={kind} empty={empty} fmt={fmt} open={setModal}/>}/>
            ))}
            <Route path="/reports" element={<Reports settings={{currency,timezone:"Asia/Kolkata",business_name:"JM Bricks"}} revision={0} owner={false} previewLoader={previewLoader} previewDate={previewDate}/>}/>
            <Route path="/settings" element={
              <div className="settings-page-layout">
                <Card className="settings-card">
                  <SectionTitle title="Business Preferences" subtitle="Preview the settings layout. Changes apply only to this session."/>
                  <div className="form-grid" style={{ marginTop: '16px' }}>
                    <Field label="Business name"><input value="JM Bricks" readOnly/></Field>
                    <Field label="Product dimension unit"><input value="Millimetres (mm)" readOnly/></Field>
                  </div>
                  <div className="form-grid" style={{ marginTop: '16px' }}>
                    <Field label="Display currency">
                      <select value={currency} onChange={e=>setCurrency(e.target.value)}>
                        <option value="INR">INR · Indian Rupee</option>
                        <option value="AED">AED · UAE Dirham</option>
                        <option value="USD">USD · US Dollar</option>
                      </select>
                    </Field>
                  </div>
                  <p className="help" style={{ margin: '8px 0 16px' }}>Changes the display symbol only; sample amounts are not converted.</p>
                  <div className="notice"><Info size={18}/><span>This is a read-only sample workspace. Sign in to your configured workspace to save real transactions.</span></div>
                </Card>
              </div>
            }/>
            <Route path="*" element={<EmptyState title="Page not found" action={<Link to="/" className="btn primary">Back to dashboard</Link>}/>}/>
          </Routes>
        </main>
        <nav className="mobile-bottom-nav" aria-label="Mobile navigation">
          {bottomNavPages.map(([name,path,Icon])=>(
            <NavLink key={path} to={path} end className={({isActive})=>`mobile-nav-item ${isActive?'active':''}`} onClick={()=>setMobile(false)}>
              <Icon size={20}/>
              <span>{name}</span>
            </NavLink>
          ))}
          <button type="button" className={`mobile-nav-item ${isMoreActive||mobile?'active':''}`} onClick={()=>setMobile(v=>!v)} aria-label="More navigation options">
            <MoreHorizontal size={20}/>
            <span>More</span>
          </button>
        </nav>
      </div>
      {modal && (
        typeof modal==='string' ? (
          modal==='Add Production' ? <DemoProduction close={()=>setModal(null)}/> : <PreviewForm kind={modal} close={()=>setModal(null)} fmt={fmt}/>
        ) : (
          <Dialog title={`Transaction ${modal.id}`} onClose={()=>setModal(null)}>
            <div className="detail-list">
              {Object.entries(modal).map(([k,v])=>(
                <div key={k}>
                  <span>{k}</span>
                  <strong>{['total','paid'].includes(k)?fmt(v):v}</strong>
                </div>
              ))}
            </div>
            <div className="notice">Sample transaction · read-only preview</div>
          </Dialog>
        )
      )}
    </div>
  );
}
const descriptions={'Sales':'Keep every order and customer payment in view.','Pending Sales':'Sales records with outstanding customer payments.','Purchases':'Track suppliers, incoming goods, and payments.','Stock Management':'Know what is available. Plan what comes next.','Production':'Turn daily production into a clear stock picture.','Expenses':'Small daily costs, clearly accounted for.','Reports':'Simple insights to help you make better decisions.','Settings':'Set up the essentials for your business.'};
function SalesChart({empty,fmt}){const[period,setPeriod]=useState('Weekly');const series=empty?[]:period==='Weekly'?weekly:monthly;return <Card className="chart-card"><SectionTitle title="Sales performance" subtitle={period==='Weekly'?'6–12 October 2026 · sample data':'May–October 2026 · October is partial'} action={<div className="segmented">{['Weekly','Monthly'].map(v=><button className={period===v?'active':''} key={v} onClick={()=>setPeriod(v)}>{v}</button>)}</div>}/><div className="chart-total">{fmt(series.reduce((a,v)=>a+v.sales,0))}<span>{period==='Weekly'?'This sample week':'Sample period'}<span className="legend-dot"/> Sales revenue</span></div>{empty?<EmptyState title="Your first sale starts the story" description="Sales trends will appear here once transactions are recorded."/>:<div className="chart" role="img" aria-label={`${period} sample sales chart; values available in table below`}><ResponsiveContainer width="100%" height="100%"><AreaChart data={series} margin={{top:15,right:12,left:-20,bottom:0}}><CartesianGrid vertical={false} stroke="#edf0ed" strokeDasharray="4 4"/><XAxis dataKey="name" axisLine={false} tickLine={false} tick={{fill:'#839087',fontSize:12}} dy={10}/><YAxis axisLine={false} tickLine={false} tickFormatter={n=>`${n/1000}k`} tick={{fill:'#839087',fontSize:11}}/><Tooltip formatter={v=>[fmt(v),'Sales']} contentStyle={{borderRadius:10,border:'1px solid #e1e7e2'}}/><Area type="monotone" dataKey="sales" stroke="#287754" strokeWidth={2.5} fill="#e8f2eb" activeDot={{r:5}} isAnimationActive={false}/></AreaChart></ResponsiveContainer></div>}<details className="chart-data"><summary>View chart values</summary><div>{series.map(s=><span key={s.name}>{s.name}: {fmt(s.sales)}</span>)}</div></details></Card>}
function TransactionCard({title,to,rows,fmt,onRow}){return <Card><SectionTitle title={title} subtitle="Latest activity in your business" action={<Link className="text-link" to={to}>View all<ArrowRight size={14}/></Link>}/><Table rows={rows} onRow={onRow} columns={[{key:'name',label:to==='/sales'?'Customer':'Supplier',render:r=><div className="name-cell"><strong>{r.name}</strong><small>{r.id} · {r.date.slice(8)} Oct 2026</small></div>},{key:'total',label:'Amount',render:r=><strong>{fmt(r.total)}</strong>},{key:'status',label:'Payment',render:r=><Badge tone={r.paid===r.total?'green':'amber'}>{r.paid===r.total?'Paid':'Partial'}</Badge>}]}/></Card>}
function Stock({empty,fmt,open}){const[q,setQ]=useState(''),[filter,setFilter]=useState('All products');const list=(empty?[]:products).filter(p=>`${p.name} ${p.code} ${p.size}`.toLowerCase().includes(q.toLowerCase())&&(filter==='All products'||status(p)===filter));return <><div className="toolbar"><div className="search"><Search size={18}/><input aria-label="Search products" placeholder="Search product name, code or size…" value={q} onChange={e=>setQ(e.target.value)}/></div><select aria-label="Stock status" value={filter} onChange={e=>setFilter(e.target.value)}>{['All products','In Stock','Low Stock','Out of Stock'].map(s=><option key={s}>{s}</option>)}</select></div><div className="stock-layout"><div className="product-grid">{list.length?list.map((p,i)=><Card className="product-card" key={p.id}><div className="product-top"><span>{p.code}</span><Badge tone={p.stock>p.min?'green':p.stock===0?'neutral':'amber'}>{status(p)}</Badge></div><div className="brick-stage"><Brick variant={i}/></div><h3>{p.name}</h3><p>{p.size}</p><div className="product-numbers"><div><strong>{number(p.stock)}</strong><small>bricks available</small></div><b>{fmt(p.price)}<small>per brick</small></b></div><div className="product-footer">Minimum stock <strong>{number(p.min)} bricks</strong></div></Card>):<Card><EmptyState/></Card>}</div><Card className="inventory-aside"><span className="eyebrow">BUILT FOR YOUR BUSINESS</span><Brick/><h2>A stronger view<br/>of your stock.</h2><p>One place for every brick size, every quantity, and your next production decision.</p><div className="inventory-tip"><TriangleAlert size={20}/><div><strong>{empty?'No stock alerts':'2 products need attention'}</strong><p>Keep an eye on minimum levels before accepting new orders.</p></div></div><Button variant="secondary" onClick={()=>open('Add Production')}><Factory size={17}/>Add production</Button><small>Sample quantities · millimetres (mm)</small></Card></div></>}
function History({kind,empty,fmt,open}){const[q,setQ]=useState(''),[from,setFrom]=useState(''),[to,setTo]=useState(''),[category,setCategory]=useState('All categories');const map={sales,purchases,production,expenses};const action={sales:'New Sale',purchases:'New Purchase',production:'Add Production',expenses:'Add Expense'};const rows=(empty?[]:map[kind]).filter(r=>`${r.name} ${r.id}`.toLowerCase().includes(q.toLowerCase())&&(!from||r.date>=from)&&(!to||r.date<=to)&&(category==='All categories'||r.category===category));return <><div className="toolbar"><div className="search"><Search size={18}/><input aria-label="Search records" placeholder="Search name or reference…" value={q} onChange={e=>setQ(e.target.value)}/></div><Field label="From"><input type="date" value={from} onChange={e=>setFrom(e.target.value)}/></Field><Field label="To"><input type="date" min={from} value={to} onChange={e=>setTo(e.target.value)}/></Field>{kind==='expenses'&&<select aria-label="Expense category" value={category} onChange={e=>setCategory(e.target.value)}>{['All categories','Labour','Electricity','Transport','Fuel','Repairs','Rent','Office expenses','Other'].map(c=><option key={c}>{c}</option>)}</select>}<Button onClick={()=>open(action[kind])}><Plus size={17}/>{action[kind]}</Button></div><Card><SectionTitle title={`${kind[0].toUpperCase()+kind.slice(1)} history`} subtitle={`${rows.length} sample records · read-only`}/><Table rows={rows} onRow={open} columns={[{key:'id',label:'Reference'},{key:'date',label:'Date'},{key:'name',label:kind==='sales'?'Customer':kind==='purchases'?'Supplier':kind==='production'?'Product':'Description'},...(kind==='production'?[{key:'lines',label:'Lines'},{key:'factor',label:'Bricks/line'},{key:'quantity',label:'Total bricks'},{key:'cement',label:'Cement sacks'},{key:'rejected',label:'Rejected'},{key:'net',label:'Net bricks',render:r=>number(r.quantity-r.rejected)}]:[{key:'total',label:'Total',render:r=>fmt(r.total)},...(kind!=='expenses'?[{key:'balance',label:'Outstanding',render:r=>fmt(r.total-r.paid)}]:[{key:'category',label:'Category'}])])]}/></Card></>}
function PreviewForm({kind,close,fmt}){const[qty,setQty]=useState(100),[price,setPrice]=useState(38),[rejected,setRejected]=useState(0),[submitted,setSubmitted]=useState(false);const isProduction=kind==='Add Production',isProduct=kind==='Add Product',isExpense=kind==='Add Expense';return <Dialog title={kind} onClose={close}><div className="notice"><Info size={18}/><span>Form preview only. Nothing is saved and stock will not change. Sign in to a connected workspace to save real transactions.</span></div>{submitted?<EmptyState title="Preview checked" description="Your sample entry passed the form checks. No transaction was saved." action={<Button onClick={close}>Done</Button>}/>:<form onSubmit={e=>{e.preventDefault();setSubmitted(true)}}><div className="form-grid"><Field label={isProduct?'Product name':'Date'} type={isProduct?'text':'date'} defaultValue={isProduct?'':previewDate} required/>{!isProduction&&!isProduct&&<Field label={isExpense?'Description':kind==='New Sale'?'Customer name':'Supplier name'} required/>}{!isExpense&&!isProduct&&<Field label="Brick product"><select onChange={e=>setPrice(products.find(p=>p.id===Number(e.target.value)).price)}>{products.map(p=><option key={p.id} value={p.id}>{p.name} · {p.code}</option>)}</select></Field>}{isProduct?<><Field label="Product code" required/><Field label="Length (mm)" type="number" min="1" required/><Field label="Width (mm)" type="number" min="1" required/><Field label="Height (mm)" type="number" min="1" required/></>:!isExpense&&<Field label={isProduction?'Quantity produced':'Quantity'} type="number" min="1" step="1" value={qty} onChange={e=>setQty(e.target.value)} required/>}{isProduction?<Field label="Damaged / rejected" type="number" min="0" max={qty} step="1" value={rejected} onChange={e=>setRejected(e.target.value)} required/>:<Field label={isExpense?'Amount':isProduct?'Selling price':'Price per brick'} type="number" min="0.01" step="0.01" value={price} onChange={e=>setPrice(e.target.value)} required/>}{isExpense&&<Field label="Category"><select>{['Labour','Electricity','Transport','Fuel','Repairs','Rent','Office expenses','Other'].map(x=><option key={x}>{x}</option>)}</select></Field>}</div><Field label="Notes (optional)"><textarea rows="2"/></Field>{!isProduct&&<div className="form-total"><span>{isProduction?'Net production':'Preview total'}</span><strong>{isProduction?`${Math.max(0,qty-rejected)} bricks`:fmt(isExpense?Number(price):qty*price)}</strong></div>}<div className="dialog-actions"><Button type="button" variant="secondary" onClick={close}>Cancel</Button><Button type="submit"><Check size={16}/>Check preview</Button></div></form>}</Dialog>}

function DemoProduction({close}){
 const [error,setError]=useState('');
 const [initial]=useState(()=>({id:'demo-unsaved',revision:0,status:'draft',date:new Intl.DateTimeFormat('en-CA',{timeZone:'Asia/Kolkata',year:'numeric',month:'2-digit',day:'2-digit'}).format(new Date()),notes:'',items:[{product_id:'',size:'',production_lines:'',default_quantity:'',actual_quantity:'',rejected_quantity:0,cement_packs_used:0}]}));
 const catalog={products:products.map(p=>({...p,id:String(p.id),brick_size:Number(p.name.split('-')[0]),default_quantity:defaults[Number(p.name.split('-')[0])],kind:'finished_brick',is_active:true,available_quantity:p.stock}))};
 return <ProductionForm initial={initial} catalog={catalog} settings={{timezone:'Asia/Kolkata'}} owner canWrite error={error} onClose={close} onSubmit={()=>setError('Nothing saved: this is demo mode. Return to sign-in and connect Supabase to save production and update stock.')}/>;
}

function PreviewPendingSales({empty,fmt,open}){
  const navigate=useNavigate();
  const [search,setSearch]=useState('');
  const [from,setFrom]=useState('');
  const [to,setTo]=useState('');
  const source=empty?[]:sales;
  const rows=filterPendingSales(source,{search,from,to});
  const summary=summarizePendingSales(rows);
  const hasFilters=Boolean(search.trim()||from||to);

  return (
    <div className="pending-sales-page">
      <div className="stats-grid pending-sales-stats-grid" style={{marginBottom:'16px'}}>
        <StatCard label="Total Outstanding Amount" value={fmt(summary.totalOutstanding)} icon={Wallet} tone="amber" foot={`Remaining balance across ${summary.count} ${summary.count===1?'sale':'sales'}`}/>
        <StatCard label="Total Pending Sales" value={number(summary.count)} icon={Clock} tone="amber" foot={`${summary.partialCount} partial · ${summary.unpaidCount} pending`}/>
        <StatCard label="Customers with Pending Payments" value={number(summary.uniqueCustomerCount)} icon={Users} tone="neutral" foot="Customers with remaining balance > ₹0"/>
      </div>
      <div className="toolbar filter-toolbar">
        <div className="filter-date-row">
          <Field label="From Date" type="date" value={from} onChange={e=>setFrom(e.target.value)}/>
          <Field label="To Date" type="date" min={from} value={to} onChange={e=>setTo(e.target.value)}/>
        </div>
        <div className="filter-action-row">
          <div className="search">
            <Search size={18}/>
            <input aria-label="Search pending sales by customer name" placeholder="Search customer name…" value={search} onChange={e=>setSearch(e.target.value)}/>
          </div>
          {hasFilters&&(
            <Button type="button" variant="secondary" onClick={()=>{setSearch('');setFrom('');setTo('');}}>
              <RotateCcw size={14}/> Clear Filters
            </Button>
          )}
        </div>
      </div>
      <Card>
        <SectionTitle title="Pending Sales" subtitle={`${summary.count} ${summary.count===1?'sale':'sales'} with outstanding balance · Total: ${fmt(summary.totalOutstanding)}`} action={<Link className="btn secondary" to="/sales"><ShoppingBag size={15}/> Go to Sales</Link>}/>
        {rows.length===0?(
          <EmptyState title={hasFilters?'No matching pending sales':'No pending sales'} description={hasFilters?'Try clearing or adjusting the customer search or date range.':'All sample sales are fully paid.'}/>
        ):(
          <>
            <div className="pending-sales-desktop-table">
              <Table rows={rows} columns={[
                {key:'date',label:'Date',render:r=><div className="name-cell"><strong>{r.date}</strong><small>{r.id}</small></div>},
                {key:'name',label:'Customer Information',render:r=><div className="name-cell"><strong>{r.name}</strong><small>{r.product}</small></div>},
                {key:'total',label:'Total Sales',render:r=><strong>{fmt(r.total)}</strong>},
                {key:'paid',label:'Paid Amount',render:r=><span style={{color:'#176B48',fontWeight:600}}>{fmt(getPaidAmount(r))}</span>},
                {key:'remaining',label:'Remaining Amount',render:r=><Badge tone="amber">{fmt(getRemainingAmount(r))}</Badge>},
                {key:'status',label:'Payment Status',render:r=>{const st=getPaymentStatus(r);return <Badge tone={st==='Partial'?'amber':'red'}>{st}</Badge>;}},
                {key:'actions',label:'Actions',render:r=><div style={{display:'inline-flex',gap:'6px',alignItems:'center'}}><Button variant="secondary" onClick={()=>open(r)}><Eye size={14}/> View</Button><Button variant="secondary" onClick={()=>navigate('/sales')}><ExternalLink size={14}/> Sales</Button></div>}
              ]}/>
            </div>
            <div className="pending-sales-mobile-cards">
              {rows.map(r=>{
                const st=getPaymentStatus(r);
                return (
                  <div className="purchase-card" key={r.id}>
                    <div className="purchase-card-header">
                      <div>
                        <div className="purchase-card-supplier">{r.name}</div>
                        <div className="purchase-card-date">{r.date} · {r.id}</div>
                      </div>
                      <Badge tone={st==='Partial'?'amber':'red'}>{st}</Badge>
                    </div>
                    <div className="purchase-card-grid">
                      <div className="purchase-card-stat">
                        <span className="purchase-card-label">Total Sales</span>
                        <strong className="purchase-card-val total-amount">{fmt(r.total)}</strong>
                      </div>
                      <div className="purchase-card-stat">
                        <span className="purchase-card-label">Paid Amount</span>
                        <strong className="purchase-card-val" style={{color:'#176B48'}}>{fmt(getPaidAmount(r))}</strong>
                      </div>
                      <div className="purchase-card-stat full-width">
                        <span className="purchase-card-label">Remaining Amount</span>
                        <strong className="purchase-card-val balance-due">{fmt(getRemainingAmount(r))}</strong>
                      </div>
                    </div>
                    <div className="purchase-card-actions">
                      <Button variant="secondary" onClick={()=>open(r)}><Eye size={15}/> View</Button>
                      <Button variant="secondary" onClick={()=>navigate('/sales')}><ExternalLink size={15}/> Sales</Button>
                    </div>
                  </div>
                );
              })}
            </div>
          </>
        )}
      </Card>
    </div>
  );
}
