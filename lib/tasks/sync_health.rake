namespace :sure do
  desc "Exit 1 when a provider connection has had no successful sync for SYNC_STALE_HOURS (default 48)"
  task sync_health: :environment do
    hours = ENV.fetch("SYNC_STALE_HOURS", SyncHealth::STALE_AFTER.in_hours.to_i).to_f
    stale = SyncHealth.stale_connections(stale_after: hours.hours)

    if stale.empty?
      puts "sync_health: ok (no connection without a successful sync for more than #{hours.to_i}h)"
      next
    end

    # The failure notifier forwards this unit's journal tail to the alert
    # topic, so print ids and statuses only: no connection or account names,
    # no provider error text. get_sync_status has the details.
    stale.each do |c|
      last = c.last_success_at ? "#{c.last_success_at.iso8601} (#{c.hours_since_success}h ago)" : "never"
      attempt = c.last_attempt || {}
      puts "sync_health: STALE #{c.provider} connection #{c.id}: last success #{last}; " \
        "latest attempt #{attempt[:status] || 'none'} #{attempt[:created_at]}".strip
    end
    exit 1
  end
end
