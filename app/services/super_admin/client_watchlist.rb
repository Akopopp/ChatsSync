# Rows for the Super Admin dashboard watchlist: clients the admin pinned, plus any
# active plan that ends within a week. Pinned clients stay listed whatever their status.
class SuperAdmin::ClientWatchlist
  EXPIRING_WITHIN = 7.days

  def rows
    accounts = Account.includes(:plan).where(id: pinned_ids + expiring_ids).to_a
    @ids = accounts.map(&:id)
    accounts.map { |account| row_for(account) }
            .sort_by { |row| [row[:days_left] || 100_000, row[:account].name.downcase] }
  end

  private

  def pinned_ids
    Account.where("internal_attributes->>'admin_pinned' = 'true'").pluck(:id)
  end

  def expiring_ids
    Account.active.where(plan_ends_at: Time.current..EXPIRING_WITHIN.from_now).pluck(:id)
  end

  def row_for(account)
    info = account.internal_attributes || {}
    {
      account: account,
      pinned: info['admin_pinned'] == true,
      state: state_for(account),
      price: info['client_price'] || account.plan&.price,
      days_left: account.plan_ends_at && ((account.plan_ends_at - Time.current) / 1.day).ceil,
      total: totals[account.id].to_i,
      received: received[account.id].to_i,
      week_total: week_totals[account.id].to_i,
      week_received: week_received[account.id].to_i,
      last_message: last_message[account.id]
    }
  end

  def state_for(account)
    return 'suspended' if account.suspended?
    return 'no_plan' if account.plan.nil?
    return 'expired' if account.plan_ends_at && account.plan_ends_at < Time.current
    return 'expiring' if account.plan_ends_at && account.plan_ends_at < EXPIRING_WITHIN.from_now

    'active'
  end

  def scope
    Message.unscoped.where(account_id: @ids)
  end

  def totals
    @totals ||= scope.group(:account_id).count
  end

  def received
    @received ||= scope.where(message_type: :incoming).group(:account_id).count
  end

  def week_totals
    @week_totals ||= scope.where('created_at > ?', 7.days.ago).group(:account_id).count
  end

  def week_received
    @week_received ||= scope.where('created_at > ?', 7.days.ago).where(message_type: :incoming).group(:account_id).count
  end

  def last_message
    @last_message ||= scope.group(:account_id).maximum(:created_at)
  end
end
