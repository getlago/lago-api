# frozen_string_literal: true

module InvoiceEmailHelper
  # Rows of the invoice email amounts, from the invoice total to the amount due, as "label amount" strings.
  def breakdown_rows(html)
    # The summary cells hold their label and amount in divs; the breakdown rows are leaf table rows.
    texts = Nokogiri::HTML(html).xpath("//td[div] | //tr[not(.//tr) and not(td/div)]")
      .map { |node| node.xpath(".//text()").map(&:text).join(" ").squish }
    first = texts.index { it.start_with?("Invoice total (incl. tax) ") }
    last = texts.rindex { it.match?(/\A(Total due|Already paid) /) }
    texts[first..last]
  end
end
