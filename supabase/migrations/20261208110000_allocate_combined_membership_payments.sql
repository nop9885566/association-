begin;

alter function public.get_association_payment_tracking(text, integer, text, text, integer, integer)
  rename to get_association_payment_tracking_base;

revoke all privileges on function public.get_association_payment_tracking_base(text, integer, text, text, integer, integer)
  from public, anon, authenticated;

create function public.get_association_payment_tracking(
  p_session_token text,
  p_academic_year integer,
  p_search text,
  p_classroom text,
  p_limit integer,
  p_offset integer
)
returns table (
  student_id text,
  child_name text,
  classroom text,
  guardian_names text,
  membership_total numeric,
  membership_paid numeric,
  membership_item_count bigint,
  membership_waiting boolean,
  membership_rejected boolean,
  semester_1_total numeric,
  semester_1_paid numeric,
  semester_1_item_count bigint,
  semester_1_waiting boolean,
  semester_1_rejected boolean,
  semester_2_total numeric,
  semester_2_paid numeric,
  semester_2_item_count bigint,
  semester_2_waiting boolean,
  semester_2_rejected boolean
)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if p_academic_year is null or p_academic_year not between 2500 and 2700 then
    raise exception using errcode = '22023', message = 'invalid_academic_year';
  end if;

  if not exists (
    select 1
    from private.caretaker_sessions as cs
    join public.caretakers as c on c.id = cs.caretaker_id
    where p_session_token ~ '^[0-9a-f]{64}$'
      and cs.token_hash = encode(extensions.digest(p_session_token, 'sha256'), 'hex')
      and cs.expires_at > now()
      and c.is_active = true
  ) then
    raise exception using errcode = '28000', message = 'invalid_session';
  end if;

  return query
  with fee_rate as (
    select coalesce(
      (
        select s.membership_amount
        from public.association_fee_schedules as s
        where s.academic_year = p_academic_year
      ),
      200::numeric
    ) as membership_amount
  ),
  base_report as (
    select *
    from public.get_association_payment_tracking_base(
      p_session_token,
      p_academic_year,
      p_search,
      p_classroom,
      p_limit,
      p_offset
    )
  ),
  combined_items as (
    select
      b.student_id,
      i.semester,
      i.amount,
      case
        when b.classroom ~ '^อ[.]' then 800::numeric
        when b.classroom ~ '^ป[.]' then 1200::numeric
        when i.amount - r.membership_amount in (800, 1200) then i.amount - r.membership_amount
        else i.amount
      end as tuition_amount,
      payment.payment_status,
      payment.submitted_amount
    from base_report as b
    join public.association_fee_student_items as i
      on i.student_id = b.student_id
      and i.academic_year = p_academic_year
      and i.fee_type = 'tuition'
      and i.semester in (1, 2)
    cross join fee_rate as r
    left join lateral (
      select
        case
          when bool_or(s.status = 'approved') then 'approved'
          when bool_or(s.status = 'waiting_for_review') then 'waiting_for_review'
          when bool_or(s.status = 'rejected') then 'rejected'
          else i.status
        end as payment_status,
        coalesce(max(s.submitted_amount), 0)::numeric as submitted_amount
      from public.association_fee_payment_submissions as s
      where s.student_item_id = i.id
        and s.is_latest = true
    ) as payment on true
  ),
  combined_payments as (
    select
      c.student_id,
      bool_or(
        c.amount = c.tuition_amount + r.membership_amount
        or c.submitted_amount >= c.tuition_amount + r.membership_amount
      ) as has_combined_payment,
      coalesce(
        sum(least(
          r.membership_amount,
          greatest(0, c.submitted_amount - c.tuition_amount)
        )) filter (
          where c.payment_status = 'approved'
            and c.submitted_amount > c.tuition_amount
        ),
        0
      )::numeric as approved_membership_amount,
      coalesce(
        bool_or(
          c.payment_status in ('submitted', 'waiting_for_review')
          and c.submitted_amount > c.tuition_amount
        ),
        false
      ) as membership_waiting,
      coalesce(
        bool_or(
          c.payment_status = 'rejected'
          and c.submitted_amount > c.tuition_amount
        ),
        false
      ) as membership_rejected,
      coalesce(
        sum(r.membership_amount) filter (
          where c.semester = 1
            and c.amount = c.tuition_amount + r.membership_amount
        ),
        0
      )::numeric as semester_1_included_membership,
      coalesce(
        sum(r.membership_amount) filter (
          where c.semester = 1
            and c.amount = c.tuition_amount + r.membership_amount
            and c.payment_status = 'approved'
        ),
        0
      )::numeric as semester_1_paid_included_membership,
      coalesce(
        sum(r.membership_amount) filter (
          where c.semester = 2
            and c.amount = c.tuition_amount + r.membership_amount
        ),
        0
      )::numeric as semester_2_included_membership,
      coalesce(
        sum(r.membership_amount) filter (
          where c.semester = 2
            and c.amount = c.tuition_amount + r.membership_amount
            and c.payment_status = 'approved'
        ),
        0
      )::numeric as semester_2_paid_included_membership
    from combined_items as c
    cross join fee_rate as r
    group by c.student_id
  ),
  membership_totals as (
    select
      b.*,
      case
        when b.membership_item_count = 0 and coalesce(c.has_combined_payment, false)
          then r.membership_amount
        else b.membership_total
      end as allocated_membership_total,
      case
        when b.membership_item_count = 0 and coalesce(c.has_combined_payment, false) then 1
        else b.membership_item_count
      end as allocated_membership_item_count,
      least(
        case
          when b.membership_item_count = 0 and coalesce(c.has_combined_payment, false)
            then r.membership_amount
          else b.membership_total
        end,
        b.membership_paid + coalesce(c.approved_membership_amount, 0)
      ) as allocated_membership_paid,
      greatest(
        0,
        b.semester_1_total - coalesce(c.semester_1_included_membership, 0)
      ) as allocated_semester_1_total,
      greatest(
        0,
        b.semester_1_paid - coalesce(c.semester_1_paid_included_membership, 0)
      ) as allocated_semester_1_paid,
      greatest(
        0,
        b.semester_2_total - coalesce(c.semester_2_included_membership, 0)
      ) as allocated_semester_2_total,
      greatest(
        0,
        b.semester_2_paid - coalesce(c.semester_2_paid_included_membership, 0)
      ) as allocated_semester_2_paid,
      coalesce(c.membership_waiting, false) as combined_membership_waiting,
      coalesce(c.membership_rejected, false) as combined_membership_rejected
    from base_report as b
    cross join fee_rate as r
    left join combined_payments as c on c.student_id = b.student_id
  )
  select
    m.student_id,
    m.child_name,
    m.classroom,
    m.guardian_names,
    m.allocated_membership_total,
    m.allocated_membership_paid,
    m.allocated_membership_item_count,
    m.allocated_membership_paid < m.allocated_membership_total
      and (m.membership_waiting or m.combined_membership_waiting),
    m.allocated_membership_paid < m.allocated_membership_total
      and (m.membership_rejected or m.combined_membership_rejected),
    m.allocated_semester_1_total,
    m.allocated_semester_1_paid,
    m.semester_1_item_count,
    m.semester_1_waiting,
    m.semester_1_rejected,
    m.allocated_semester_2_total,
    m.allocated_semester_2_paid,
    m.semester_2_item_count,
    m.semester_2_waiting,
    m.semester_2_rejected
  from membership_totals as m;
end;
$$;

revoke all privileges on function public.get_association_payment_tracking(text, integer, text, text, integer, integer)
  from public, anon, authenticated;
grant execute on function public.get_association_payment_tracking(text, integer, text, text, integer, integer)
  to anon;

notify pgrst, 'reload schema';

commit;
