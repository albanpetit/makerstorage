# Partial deliveries: how much of an order line has already come into stock
# (Order#receive_line!). Lines of orders received before this column existed
# were received in full.
class AddReceivedQuantityToOrderLines < ActiveRecord::Migration[8.1]
  def up
    add_column :order_lines, :received_quantity, :decimal, precision: 15, scale: 3, default: 0, null: false
    execute <<~SQL
      UPDATE order_lines SET received_quantity = quantity
      WHERE order_id IN (SELECT id FROM orders WHERE status = 'received')
    SQL
  end

  def down
    remove_column :order_lines, :received_quantity
  end
end
