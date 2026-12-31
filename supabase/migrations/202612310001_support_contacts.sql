insert into public.support_settings (id, support_email, whatsapp_url, telegram_url)
values (true, 'infolinkbonusinvest@gmail.com', 'https://wa.me/250782531515', 'http://t.me/LinkBBonus')
on conflict (id) do update
set whatsapp_url = excluded.whatsapp_url,
    telegram_url = excluded.telegram_url,
    updated_at = now();
