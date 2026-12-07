class Assistant::Function::GetSyncStatus < Assistant::Function
  class << self
    def name
      "get_sync_status"
    end

    def description
      <<~INSTRUCTIONS
        Use this to check whether the user's bank and brokerage connections
        (SimpleFIN, Plaid and other providers) are syncing.

        Returns one entry per connection: provider, name, status (for example
        `requires_update` when the user must reconnect), whether a sync is
        running, when it last synced successfully, the latest attempt with its
        error and any per-account provider errors, and `stale` when there has
        been no successful sync for more than `stale_after_hours`.
        `healthy` is false when any connection is stale.

        Only connections the user may manage are listed.

        Use the connection `id` with refresh_sync to queue a new sync.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(required: [], properties: {})
  end

  def call(_params = {})
    health = SyncHealth.new(family, user: user)

    {
      as_of: Time.current.iso8601,
      stale_after_hours: SyncHealth::STALE_AFTER.in_hours.to_i,
      healthy: health.healthy?,
      family_sync: health.family_sync,
      connections: health.connections.map(&:as_json)
    }
  end
end
