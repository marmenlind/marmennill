# For compiler verification and the context baseline in temporary copies.
# Exercise the library with its dummy driver without connecting to a database.
require "./spec/spec_helper"

DB.open("dummy://localhost") do |db|
  db.using_connection { |conn| conn.server_name }
  db.transaction { |tx| tx.begin_transaction.rollback }
  db.close
end
DB.connect("dummy://localhost") { |conn| conn.driver_name }
