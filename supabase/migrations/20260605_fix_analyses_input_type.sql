-- Corrige o CHECK de analyses.input_type para os tipos realmente enviados pelo app.
--
-- O app envia input_type = 'text' | 'sms' | 'whatsapp' | 'email':
--   - gmail_service.dart          -> 'email'
--   - sms_monitor_service.dart    -> 'sms'
--   - notification_service.dart   -> 'whatsapp' | 'email'
--   - home_page / share_extension -> 'text'
--
-- O CHECK original permitia apenas ('text','image'), fazendo o INSERT da Edge
-- Function `analyze` violar a constraint e retornar 400 para toda análise de
-- SMS/WhatsApp/e-mail — o usuário via erro mesmo com a IA funcionando e nada era
-- salvo no histórico.
--
-- Aplicar no Supabase SQL Editor ou via CLI: supabase db push

alter table public.analyses
  drop constraint if exists analyses_input_type_check;

alter table public.analyses
  add constraint analyses_input_type_check
  check (input_type in ('text', 'image', 'sms', 'whatsapp', 'email'));
