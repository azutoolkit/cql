module CQL
  # Offset pagination arithmetic, shared by models and repositories.
  module Paging
    # The OFFSET of a 1-based *page* holding *per_page* rows.
    def self.offset(page : Int32, per_page : Int32) : Int32
      raise ArgumentError.new("page must be 1 or greater, got #{page}") if page < 1
      raise ArgumentError.new("per_page must be 1 or greater, got #{per_page}") if per_page < 1
      (page - 1) * per_page
    end
  end
end
