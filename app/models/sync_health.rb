# Read-only health view of a family's provider connections (Plaid, SimpleFIN,
# ...): when each last synced successfully, what its latest attempt said, and
# whether it is stale. The MCP tools (get_sync_status) and the operator check
# (`rails sure:sync_health`) both read it, so they cannot disagree.
#
# Health comes from the sync records, not the job queue: a sync that fails
# inside its job leaves Sidekiq empty and healthy while no data arrives.
#
# With a user, only connections that user may manage are listed (the same
# rule as the connector pages: ProviderItemOwnable#manageable_by?, admin-only
# for providers without it). Without one (the operator check) all are.
class SyncHealth
  STALE_AFTER = 48.hours
  MAX_ERRORS = 10
  MAX_ERROR_LENGTH = 300
  # A sync pending or running for longer than this is assumed lost (a
  # worker restart); it no longer counts as running. Long enough for a
  # SimpleFIN import waiting out "not ready" answers.
  LIVE_SYNC_WINDOW = 30.minutes
  # Providers whose data is pushed from a device when its owner chooses
  # (FinanceKit uploads from iOS, foreground-only allowed): no cadence to
  # expect, so they are listed but never stale.
  CLIENT_PUSHED_ASSOCIATIONS = %i[financekit_items].freeze

  Connection = Data.define(
    :item, :id, :provider, :name, :status, :syncing, :last_success_at,
    :last_attempt, :accounts_count, :stale
  ) do
    def hours_since_success(now = Time.current)
      return nil unless last_success_at

      ((now - last_success_at) / 1.hour).round(1)
    end

    def as_json(*)
      {
        id: id,
        provider: provider,
        name: name,
        status: status,
        syncing: syncing,
        last_success_at: last_success_at&.iso8601,
        hours_since_success: hours_since_success,
        stale: stale,
        last_attempt: last_attempt,
        accounts_count: accounts_count
      }
    end
  end

  class << self
    # Stale connections across every family: what the operator check pages on.
    def stale_connections(now: Time.current, stale_after: STALE_AFTER)
      Family::Syncer.syncable_item_associations.flat_map do |association|
        klass = Family.reflect_on_association(association).klass
        syncable_ids = klass.syncable.pluck(:id).to_set
        listed_scope(klass).map do |item|
          connection_for(item, association, now:, stale_after:, syncable: syncable_ids.include?(item.id))
        end
      end.select(&:stale)
    end

    # Every connection not being deleted, including ones a provider's
    # `syncable` scope leaves out because they need reauthentication: those
    # have stopped importing and must still show up (and page).
    # A connection the user ended (status "revoked", e.g. a replaced
    # FinanceKit publisher) keeps its history but is not expected to sync.
    def listed_scope(relation)
      scope =
        if relation.respond_to?(:active) then relation.active
        elsif relation.column_names.include?("scheduled_for_deletion") then relation.where(scheduled_for_deletion: false)
        else relation.all
        end
      scope = scope.where.not(status: "revoked") if relation.column_names.include?("status")
      scope
    end

    # Measured from when a running sync started (a queue backlog must not
    # hide a job that has only just begun), or from creation while pending.
    def live_syncs(relation)
      relation.incomplete.where(cancel_requested_at: nil)
        .where("COALESCE(syncs.syncing_at, syncs.created_at) > ?", LIVE_SYNC_WINDOW.ago)
    end

    # `syncable`: whether the provider would sync it now. A connection that
    # cannot sync and never tried (no credentials yet, or a client-side
    # provider with no upload) is not stale; one that tried before, is.
    def connection_for(item, association, now: Time.current, stale_after: STALE_AFTER, syncable: true)
      # The newest completion, not the newest completed row by creation: syncs
      # can overlap. Rows without completed_at (older data) fall back to
      # updated_at.
      linked_accounts = accounts_count(item)
      # Once accounts are linked, a balances-only run (SimpleFIN marks it in
      # sync_stats) imports no transactions, so it is not a success for
      # freshness; it still shows up as the latest attempt. With nothing
      # linked, balances-only discovery is the whole sync and does count.
      # sync_stats is JSON in a text column, written by Ruby's JSON (no
      # whitespace).
      completed = item.syncs.completed
      if linked_accounts.to_i.positive?
        completed = completed.where("syncs.sync_stats IS NULL OR syncs.sync_stats NOT LIKE ?", '%"balances_only":true%')
      end
      last_success_at = completed.maximum(:completed_at) || completed.maximum(:updated_at)
      latest = item.syncs.ordered.first
      # A connection that has never synced is stale only once it is old enough
      # to have had its first nightly run.
      reference = last_success_at || item.created_at

      Connection.new(
        item: item,
        id: item.id,
        provider: association.to_s.delete_suffix("_items"),
        name: item.try(:name).presence || item.try(:institution_name).presence || association.to_s.humanize,
        status: effective_status(item, latest),
        # Persisted state, not Syncable#syncing? (a 5-minute UI window): a
        # slow SimpleFIN sync can run longer than that.
        syncing: live_syncs(item.syncs).exists?,
        last_success_at: last_success_at,
        last_attempt: attempt_summary(latest),
        accounts_count: linked_accounts,
        # Eligible once it could sync, did sync, or ever tried to (a first
        # import that failed and then lost its session still counts).
        stale: CLIENT_PUSHED_ASSOCIATIONS.exclude?(association.to_sym) &&
          (syncable || last_success_at.present? || latest.present?) && reference < now - stale_after
      )
    end

    def attempt_summary(sync)
      return nil unless sync

      summary = {
        id: sync.id,
        status: sync.status,
        created_at: sync.created_at&.iso8601,
        completed_at: sync.completed_at&.iso8601,
        failed_at: sync.failed_at&.iso8601,
        error: sync.error.presence&.truncate(MAX_ERROR_LENGTH)
      }
      errors = Array(sync.sync_stats.is_a?(Hash) ? sync.sync_stats["errors"] : nil).first(MAX_ERRORS).map do |error|
        next error unless error.is_a?(Hash)

        error.slice("name", "category", "message").tap do |e|
          e["message"] = e["message"].to_s.truncate(MAX_ERROR_LENGTH) if e.key?("message")
        end
      end
      summary[:errors] = errors if errors.any?
      summary.compact
    end

    # The status the connection pages show (ProviderConnectionStatus): a
    # session can expire while the stored status still says good.
    def effective_status(item, latest_sync)
      return item.effective_status(latest_sync: latest_sync) if item.respond_to?(:setup_token_update_required?) && item.respond_to?(:effective_status)
      return "requires_update" if item.respond_to?(:needs_login?) && item.needs_login? == true

      item.try(:status)
    end

    def manageable?(item, user)
      return true if user.nil?
      return item.manageable_by?(user) if item.respond_to?(:manageable_by?)

      user.admin?
    end

    private
      def accounts_count(item)
        accounts = item.try(:accounts)
        accounts.respond_to?(:size) ? accounts.size : nil
      end
  end

  attr_reader :family, :user, :now, :stale_after

  def initialize(family, user: nil, now: Time.current, stale_after: STALE_AFTER)
    @family = family
    @user = user
    @now = now
    @stale_after = stale_after
  end

  def connections
    @connections ||= Family::Syncer.syncable_item_associations.flat_map do |association|
      items = family.public_send(association)
      syncable_ids = items.syncable.pluck(:id).to_set
      self.class.listed_scope(items).filter_map do |item|
        next unless self.class.manageable?(item, user)

        self.class.connection_for(item, association, now:, stale_after:, syncable: syncable_ids.include?(item.id))
      end
    end
  end

  # Ids are unique per provider table only, so a bare id can match more than
  # one connection; callers pass the provider to disambiguate.
  def matching_connections(id, provider: nil)
    connections.select do |connection|
      connection.id.to_s == id.to_s && (provider.blank? || connection.provider == provider.to_s)
    end
  end

  def find_connection(id, provider: nil)
    matches = matching_connections(id, provider:)
    matches.first if matches.one?
  end

  def healthy?
    connections.none?(&:stale)
  end

  def family_sync
    self.class.attempt_summary(family.syncs.ordered.first)
  end
end
