module CQL
  # Offset pagination arithmetic, shared by models and repositories.
  module Paging
    # The OFFSET of a 1-based *page* holding *per_page* rows. A page past `Int32::MAX` rows (a number from a URL, say)
    # gets that offset, which is past the last row too.
    def self.offset(page : Int32, per_page : Int32) : Int32
      raise ArgumentError.new("page must be 1 or greater, got #{page}") if page < 1
      raise ArgumentError.new("per_page must be 1 or greater, got #{per_page}") if per_page < 1
      Math.min((page.to_i64 - 1) * per_page, Int32::MAX.to_i64).to_i32
    end

    # *limit* itself, once it is known to ask for at least one row: a negative LIMIT is unbounded on SQLite.
    def self.limit(limit : Int32, name : String = "limit") : Int32
      raise ArgumentError.new("#{name} must be 1 or greater, got #{limit}") if limit < 1
      limit
    end
  end
end
