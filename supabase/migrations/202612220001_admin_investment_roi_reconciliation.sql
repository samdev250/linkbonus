-- Reconcile active admin-created investments with the plan ROI fields used by
-- the automatic ROI processor, and ensure the processor is scheduled.

update public.investments i
set roi_rate_bps = coalesce(nullif(i.roi_rate_bps, 0), p.roi_rate_bps),
    roi_interval_hours = coalesce(nullif(i.roi_interval_hours, 0), p.roi_interval_hours, 24),
    activated_at = coalesce(i.activated_at, i.created_at, now()),
    last_roi_at = coalesce(i.last_roi_at, i.activated_at, i.created_at, now()),
    next_roi_at = coalesce(
      i.next_roi_at,
      coalesce(i.activated_at, i.created_at, now())
        + make_interval(hours => coalesce(nullif(i.roi_interval_hours, 0), p.roi_interval_hours, 24))
    ),
    updated_at = now()
from public.investment_plans p
where i.plan_id = p.id
  and i.status = 'active'
  and i.creation_source = 'admin'
  and (
    i.roi_rate_bps is null
    or i.roi_rate_bps = 0
    or i.roi_interval_hours is null
    or i.roi_interval_hours = 0
    or i.next_roi_at is null
  );

do $$
declare
  v_job_id bigint;
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    begin
      for v_job_id in
        select jobid from cron.job where jobname = 'linkbonus-process-due-roi'
      loop
        perform cron.unschedule(v_job_id);
      end loop;
      perform cron.schedule(
        'linkbonus-process-due-roi',
        '* * * * *',
        'select public.process_due_roi(100);'
      );
    exception when others then
      raise notice 'Could not schedule automatic ROI: %', sqlerrm;
    end;
  end if;
end;
$$;

-- Credit investments that became due while the schedule was absent or stopped.
do $$
begin
  if to_regprocedure('public.process_due_roi(integer)') is not null then
    perform public.process_due_roi(1000);
  end if;
end;
$$;
