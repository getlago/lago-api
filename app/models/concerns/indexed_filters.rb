# frozen_string_literal: true

module IndexedFilters
  # Billing looks up the same filters for each segment of a product, or each filter of a charge,
  # so their index is built once per load of the `filters` association.
  def filter_index
    # `association` would cache an unloaded association, which callers read as preloaded filters.
    return yield unless association_cached?(:filters) && association(:filters).loaded?

    target = association(:filters).target
    unless @filter_index && @filter_index[:target].equal?(target) && @filter_index[:size] == target.size
      @filter_index = {target:, size: target.size, index: yield}
    end

    @filter_index[:index]
  end
end
