# One editable table of every client account: plan, price, expiry, status and activity.
class SuperAdmin::ClientsController < SuperAdmin::ApplicationController
  EDITABLE_INFO = %w[client_price client_phone admin_notes].freeze

  def index
    @plans = Plan.order(:price).to_a
    @clients = Account.includes(:plan).order(:id).map { |account| client_row(account) }
    @summary = summary_for(@clients)
    @daily_messages = Message.unscoped.where('created_at > ?', 13.days.ago.beginning_of_day)
                             .group_by_day(:created_at, range: 13.days.ago.beginning_of_day..Time.current).count.to_a
  end

  def update
    account = Account.find(params[:id])
    attrs = params.require(:client).permit(:plan_id, :plan_ends_at, :status, *EDITABLE_INFO)
    account.plan_id = attrs[:plan_id].presence
    account.plan_ends_at = attrs[:plan_ends_at].presence&.then { |date| Time.zone.parse(date).end_of_day }
    account.status = attrs[:status] if Account.statuses.key?(attrs[:status])
    info = EDITABLE_INFO.index_with { |key| attrs[key].to_s.strip.presence }
    info['client_price'] = info['client_price']&.delete(',')&.to_i
    account.internal_attributes = account.internal_attributes.merge(info)
    if account.save
      redirect_to super_admin_clients_path(anchor: "client-#{account.id}"), notice: "#{account.name} updated"
    else
      redirect_to super_admin_clients_path(anchor: "client-#{account.id}"), alert: account.errors.full_messages.to_sentence
    end
  end

  # Keeps a client on the dashboard watchlist whatever its status
  def pin
    account = Account.find(params[:id])
    pinned = account.internal_attributes['admin_pinned'] != true
    account.update!(internal_attributes: account.internal_attributes.merge('admin_pinned' => pinned))
    redirect_back fallback_location: super_admin_clients_path,
                  notice: "#{account.name} #{pinned ? 'pinned to' : 'removed from'} the dashboard"
  end

  private

  def client_row(account)
    info = account.internal_attributes || {}
    price = info['client_price'] || account.plan&.price
    {
      account: account,
      pinned: info['admin_pinned'] == true,
      owner: owners[account.id],
      numbers: whatsapp_numbers[account.id] || [],
      price: price,
      monthly: monthly_value(price, account.plan),
      custom_price: info['client_price'].present?,
      phone: info['client_phone'],
      notes: info['admin_notes'],
      state: state_for(account),
      days_left: account.plan_ends_at && ((account.plan_ends_at - Time.current) / 1.day).ceil,
      messages_week: messages_week[account.id].to_i,
      last_message: last_message[account.id],
      ai_used: ai_used[account.id].to_i,
      ai_limit: account.plan&.limits&.dig('ai_replies_monthly')
    }
  end

  def state_for(account)
    return 'suspended' if account.suspended?
    return 'no_plan' if account.plan.nil?
    return 'expired' if account.plan_ends_at && account.plan_ends_at < Time.current
    return 'expiring' if account.plan_ends_at && account.plan_ends_at < 7.days.from_now

    'active'
  end

  def monthly_value(price, plan)
    return 0 if price.blank?

    days = plan&.duration_days.to_i.positive? ? plan.duration_days : 30
    (price * 30.0 / days).round
  end

  def summary_for(clients)
    paying = clients.select { |c| %w[active expiring].include?(c[:state]) }
    {
      total: clients.size,
      active: paying.size,
      expiring: clients.count { |c| c[:state] == 'expiring' },
      expired: clients.count { |c| c[:state] == 'expired' },
      suspended: clients.count { |c| c[:state] == 'suspended' },
      no_plan: clients.count { |c| c[:state] == 'no_plan' },
      monthly_income: paying.sum { |c| c[:monthly] },
      messages_week: clients.sum { |c| c[:messages_week] }
    }
  end

  def owners
    @owners ||= AccountUser.where(role: :administrator).includes(:user).order(:id)
                           .each_with_object({}) { |au, map| map[au.account_id] ||= au.user }
  end

  def whatsapp_numbers
    @whatsapp_numbers ||= Inbox.where(channel_type: 'Channel::Whatsapp').includes(:channel)
                               .each_with_object(Hash.new { |h, k| h[k] = [] }) do |inbox, map|
      map[inbox.account_id] << inbox.channel&.phone_number
    end
  end

  def messages_week
    @messages_week ||= Message.unscoped.where('created_at > ?', 7.days.ago).group(:account_id).count
  end

  def last_message
    @last_message ||= Message.unscoped.where('created_at > ?', 90.days.ago).group(:account_id).maximum(:created_at)
  end

  def ai_used
    @ai_used ||= UsageCounter.where(metric: 'ai_replies', period: 'cycle').where('period_start > ?', 32.days.ago.to_date)
                             .group(:account_id).maximum(:count)
  end
end
