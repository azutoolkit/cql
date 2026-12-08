require "../spec_helper"

QuotedDDL = CQL::Schema.define(
  :quoted_ddl, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("ddl_quoting_spec.db"), quote_identifiers: true) do
  table :group do
    primary :id, Int64, auto_increment: true
    column :select, String
  end

  table :order do
    primary :id, Int64, auto_increment: true
    column :group, Int64
    column :"line item", String, null: true
    foreign_key [:group], references: :group, references_columns: [:id], name: "fk_order_group"
    unique_constraint [:group, :"line item"], "uq_order_group"
    check_constraint %("group" > 0), "ck_order_group"
    index [:group], name: "idx_order_group"
  end
end

describe "DDL with quote_identifiers" do
  order = QuotedDDL.tables[:order]
  sqlite = -> { Expression::Generator.new(CQL::Adapter::SQLite, true) }
  pg = -> { Expression::Generator.new(CQL::Adapter::Postgres, true) }
  mysql = -> { Expression::Generator.new(CQL::Adapter::MySql, true) }
  plain = -> { Expression::Generator.new(CQL::Adapter::Postgres) }

  it "quotes every name in CREATE TABLE" do
    Expression::CreateTable.new(order).accept(pg.call).should eq(
      %(CREATE TABLE IF NOT EXISTS "order" ("id" BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY, "group" BIGINT NOT NULL, "line item" TEXT, CONSTRAINT "fk_order_group" FOREIGN KEY ("group") REFERENCES "group" ("id"), CONSTRAINT "uq_order_group" UNIQUE ("group", "line item"), CONSTRAINT "ck_order_group" CHECK ("group" > 0))))
  end

  it "quotes with the dialect's own quotes" do
    sql = Expression::CreateTable.new(QuotedDDL.tables[:group]).accept(mysql.call)
    sql.should eq("CREATE TABLE IF NOT EXISTS `group` (`id` BIGINT PRIMARY KEY AUTO_INCREMENT, `select` TEXT NOT NULL)")
  end

  it "quotes inline constraints on MySQL and SQLite, default foreign key name included" do
    table = CQL::Table.new(:order, QuotedDDL)
    table.column :group, Int64
    table.column :"a`b", Int64
    table.foreign_key [:group, :"a`b"], references: :group, references_columns: [:id, :"x\"y"]
    table.unique_constraint [:group], "uq_group"

    Expression::CreateTable.new(table).accept(mysql.call).should eq(
      "CREATE TABLE IF NOT EXISTS `order` (`group` BIGINT NOT NULL, `a``b` BIGINT NOT NULL, " \
      "CONSTRAINT `fk_order_group_a``b` FOREIGN KEY (`group`, `a``b`) REFERENCES `group` (`id`, `x\"y`) " \
      "ON DELETE NO ACTION ON UPDATE NO ACTION, CONSTRAINT `uq_group` UNIQUE (`group`))")
    Expression::CreateTable.new(table).accept(sqlite.call).should eq(
      %(CREATE TABLE IF NOT EXISTS "order" ("group" BIGINT NOT NULL, "a`b" BIGINT NOT NULL, FOREIGN KEY ("group", "a`b") REFERENCES "group" ("id", "x""y") ON DELETE NO ACTION ON UPDATE NO ACTION, CONSTRAINT "uq_group" UNIQUE ("group"))))
  end

  it "needs a name for an index on a column that is not a plain identifier" do
    index = CQL::Index.new(order, [:"line item"])
    expect_raises(ArgumentError, /Invalid index name/) { Expression::CreateIndex.new(index).accept(pg.call) }
    named = CQL::Index.new(order, [:"line item"], name: "idx_order_item")
    Expression::CreateIndex.new(named).accept(pg.call).should eq(%(CREATE INDEX "idx_order_item" ON "order" ("line item")))
  end

  it "leaves names alone without the flag" do
    Expression::CreateTable.new(QuotedDDL.tables[:group]).accept(plain.call)
      .should eq("CREATE TABLE IF NOT EXISTS group (id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY, select TEXT NOT NULL)")
  end

  it "quotes DROP, TRUNCATE and index statements" do
    Expression::DropTable.new(order).accept(pg.call).should eq(%(DROP TABLE IF EXISTS "order"))
    Expression::TruncateTable.new(order).accept(pg.call).should eq(%(TRUNCATE TABLE "order"))
    index = order.indexes.first
    Expression::CreateIndex.new(index).accept(pg.call).should eq(%(CREATE INDEX "idx_order_group" ON "order" ("group")))
    Expression::DropIndex.new(index).accept(mysql.call).should eq("DROP INDEX `idx_order_group` ON `order`")
    qualified = CQL::Index.new(order, [:group], name: "app.idx_order_group")
    Expression::DropIndex.new(qualified).accept(pg.call).should eq(%(DROP INDEX IF EXISTS "app"."idx_order_group"))
  end

  it "quotes ALTER TABLE actions" do
    alter = ->(action : Expression::AlterAction, generator : Expression::Generator) do
      Expression::AlterTable.new(order, action).accept(generator)
    end
    group = order.columns[:group]

    alter.call(Expression::AddColumn.new(order.columns[:"line item"]), pg.call).should eq(%(ALTER TABLE "order" ADD COLUMN "line item" TEXT))
    alter.call(Expression::DropColumn.new("line item"), pg.call).should eq(%(ALTER TABLE "order" DROP COLUMN "line item"))
    alter.call(Expression::RenameColumn.new(group, "team"), pg.call).should eq(%(ALTER TABLE "order" RENAME COLUMN "group" TO "team"))
    alter.call(Expression::RenameColumn.new(group, "team"), mysql.call).should eq("ALTER TABLE `order` CHANGE `group` `team` BIGINT NOT NULL")
    alter.call(Expression::ChangeColumn.new(group, Int64), pg.call).should eq(%(ALTER TABLE "order" ALTER COLUMN "group" TYPE BIGINT))
    alter.call(Expression::RenameTable.new(order, "purchase"), mysql.call).should contain("RENAME TABLE `order` TO `purchase`")
    alter.call(Expression::AddForeignKey.new(order.foreign_keys.first), pg.call).should eq(
      %(ALTER TABLE "order" ADD CONSTRAINT "fk_order_group" FOREIGN KEY ("group") REFERENCES "group" ("id") ON DELETE NO ACTION ON UPDATE NO ACTION))
    alter.call(Expression::DropForeignKey.new("fk_order_group", "order"), pg.call).should eq(%(ALTER TABLE "order" DROP CONSTRAINT "fk_order_group"))
  end

  it "escapes a quote inside a name" do
    Expression::DropColumn.new(%(a"b)).accept(pg.call).should eq(%(DROP COLUMN "a""b"))
    Expression::DropColumn.new("a`b").accept(mysql.call).should eq("DROP COLUMN `a``b`")
  end

  it "still refuses a name that is not an identifier without the flag" do
    expect_raises(ArgumentError, /Invalid column name/) { Expression::DropColumn.new("line item").accept(plain.call) }
  end

  it "still refuses constraint and index names that are not identifiers" do
    index = CQL::Index.new(order, [:group], name: %(x"; DROP TABLE "order"; --))
    expect_raises(ArgumentError, /Invalid index name/) { Expression::CreateIndex.new(index).accept(pg.call) }
    expect_raises(ArgumentError, /Invalid foreign key name/) { Expression::DropForeignKey.new("x y", "order").accept(pg.call) }
  end

  it "creates, alters and drops reserved-word tables on SQLite" do
    QuotedDDL.tables[:group].create!
    order.create!
    begin
      QuotedDDL.insert.into(:group).values(select: "a").commit
      QuotedDDL.insert.into(:order).values(group: 1_i64, "line item": "x").commit
      QuotedDDL.alter(:order) { rename_column :"line item", :item }
      QuotedDDL.query.from(:order).select(:item).all(as: String).should eq(["x"])
      QuotedDDL.exec(Expression::CreateTable.new(order).accept(sqlite.call)) # IF NOT EXISTS: a no-op that must still parse
    ensure
      order.drop!
      QuotedDDL.tables[:group].drop!
    end
  end
end
