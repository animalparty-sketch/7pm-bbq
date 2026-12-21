// ============================================================
// 扫码点餐 · 配置（只需要改这里）
// anon public key 本来就是公开用的，配合 RLS 策略使用。
// 绝对不要填 service_role key 或数据库密码到这里。
// ============================================================
window.QR_ORDER_CONFIG = {
  supabaseUrl: 'https://kcrxhenmrqgdxkrflptf.supabase.co',
  supabaseAnonKey: 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6ImtjcnhoZW5tcnFnZHhrcmZscHRmIiwicm9sZSI6ImFub24iLCJpYXQiOjE3OTc4MjMzMDMsImV4cCI6MjExMzM5OTMwM30._qe7jGLSqSTuhGzXsn-j5j2G9CA78y7GnIF6bJ6F4Ks',
  shopName: '7PM BBQ 七点烧烤',
  currency: 'RM'
};
