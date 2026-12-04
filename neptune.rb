# encoding: utf-8

require 'pluto'
require 'nokogiri'
require 'uri'
require 'cgi'
require 'i18n'

ALLOWED_HTML_TAGS = %w[
    a b blockquote br cite code div em i img li ol p pre q span strong sub sup
    table tbody td th thead tr ul
].freeze
ALLOWED_HTML_CLASSES = %w[arxiv-authors authors].freeze
DANGEROUS_HTML_TAGS = %w[
    base button embed form iframe input link meta object script select style svg
    textarea
].freeze

def absolute_feed_url(value, base_url)
    value = value.to_s.strip
    return value if value.empty? || base_url.nil? || base_url.to_s.empty?
    URI(base_url).merge(value).to_s
rescue URI::Error
    value
end

def safe_url?(value, schemes)
    uri = URI.parse(value.to_s.strip)
    uri.scheme.nil? || schemes.include?(uri.scheme.downcase)
rescue URI::Error
    false
end

def sanitize_node_attributes(node, base_url)
    name = node.name.downcase
    attrs = node.attribute_nodes.to_h { |attr| [attr.name.downcase, attr.value] }
    node.attribute_nodes.each { |attr| node.remove_attribute(attr.name) }

    if name == 'a'
        href = absolute_feed_url(attrs['href'], base_url)
        if !href.empty? && safe_url?(href, %w[http https mailto])
            node['href'] = href
            node['rel'] = 'noopener noreferrer'
        end
        node['title'] = attrs['title'] if attrs['title'] && !attrs['title'].empty?
    elsif name == 'img'
        src = absolute_feed_url(attrs['src'], base_url)
        return node.remove if src.empty? || !safe_url?(src, %w[http https])

        node['src'] = src
        node['alt'] = attrs['alt'] if attrs['alt'] && !attrs['alt'].empty?
        node['title'] = attrs['title'] if attrs['title'] && !attrs['title'].empty?
        %w[width height].each do |dimension|
            value = attrs[dimension]
            node[dimension] = value if value&.match?(/\A\d{1,4}\z/)
        end
        node['loading'] = 'lazy'
    elsif name == 'p'
        classes = attrs['class'].to_s.split.select { |klass| ALLOWED_HTML_CLASSES.include?(klass) }
        node['class'] = classes.join(' ') unless classes.empty?
    end
end

def sanitize_html_fragment(src, base_url = nil)
    fragment = Nokogiri::HTML.fragment(src.to_s)
    nodes = []
    fragment.traverse { |node| nodes << node }
    nodes.reverse_each do |node|
        next if node == fragment

        if node.comment?
            node.remove
        elsif node.element?
            name = node.name.downcase
            if DANGEROUS_HTML_TAGS.include?(name)
                node.remove
            elsif ALLOWED_HTML_TAGS.include?(name)
                sanitize_node_attributes(node, base_url)
            else
                node.replace(node.children)
            end
        end
    end
    fragment.to_html
rescue
    CGI.escapeHTML(src.to_s)
end

def globalize_imgs(src, base_url)
    sanitize_html_fragment(src, base_url)
end

def author_link(author)
    author = author.to_s
    '<a href="https://dblp.uni-trier.de/search?q=' + CGI.escape(author) + '">' +
        CGI.escapeHTML(author) + '</a>'
end

# Feeds whose items are papers (arXiv, ECCC). The HTML page lists each such
# feed's papers for a day in one section instead of one section per paper.
def paper_feed?(feed)
    feed.location.to_s.start_with?('arxiv') ||
        feed.url.to_s.include?('eccc.weizmann.ac.il')
end

# Split a paper item into [title, authors_html, abstract_html] for the page.
def paper_parts(item)
    title = item.title.to_s
    authors = nil
    abstract = (item.summary.presence || item.content).to_s

    fragment = Nokogiri::HTML.fragment(abstract)
    node = fragment.at_css('p.arxiv-authors')
    if node
        # arXiv: the fetcher prepends <p class="arxiv-authors"><b>Authors:</b> ...</p>
        node.at_css('b')&.remove
        authors = node.inner_html.strip
        node.remove
        abstract = fragment.to_html
    else
        # ECCC: titles look like "TR26-359 | Title | Author One, Author Two"
        parts = title.split('|').map(&:strip)
        if parts.length >= 3 && parts[0].match?(/\ATR\d+-\d+\z/)
            title = parts[1..-2].join(' | ')
            authors = parts[-1].split(/\s*,\s*/).reject(&:empty?)
                               .map { |author| author_link(author) }.join(', ')
            # ECCC abstracts are plain text with blank lines between paragraphs
            unless abstract.include?('<p')
                abstract = abstract.strip.split(/\n\s*\n/).map { |par| "<p>#{par}</p>" }.join
            end
        end
    end
    [title, authors, abstract]
end

# Group items by day, like Pluto's ItemCursor. Returns [[first_item, entries], ...]
# where each entry is [feed, papers] for a paper feed, or [nil, [item]] otherwise.
# A paper feed's entry sits where that feed's first item of the day would be.
def day_groups(items)
    days = []
    items.each do |item|
        day = item.updated.to_date
        days << [item, [], {}] if days.empty? || days.last[0].updated.to_date != day
        entries, papers = days.last[1], days.last[2]
        if paper_feed?(item.feed)
            unless papers[item.feed.id]
                papers[item.feed.id] = []
                entries << [item.feed, papers[item.feed.id]]
            end
            papers[item.feed.id] << item
        else
            entries << [nil, [item]]
        end
    end
    days.map { |first_item, entries, _| [first_item, entries] }
end

def sanitize_stored_items!
    Pluto::Model::Item.find_each do |item|
        attrs = {}
        attrs[:summary] = sanitize_html_fragment(item.summary, item.url) if item.summary.present?
        attrs[:content] = sanitize_html_fragment(item.content, item.url) if item.content.present?
        item.update_columns(attrs) unless attrs.empty?
    end
end

def quote_dc_creators(src)
    begin
        doc = Nokogiri::XML(src)
        doc.xpath('//dc:creator').each do |node|
            node.content = node.children.select{|child| !child.text?}.map{|child| child.to_s}.join(', ')
        end
        return doc.to_s
    rescue
        return src
    end
end

# map \'o to ó or \'a to á or ...
def replace_latex_accents(s)
    'Ä ä B̈ b̈ C̈ c̈ Ë ë Ḧ ḧ Ï ï K̈ k̈ M̈ m̈ N̈ n̈ Ö ö P̈ p̈ Q̈ q̈ S̈ s̈ T̈ ẗ Ü ü V̈ v̈ Ẅ ẅ Ẍ ẍ Ÿ ÿ Z̈ z̈'.split(' ').zip(
    'A a B b C c E e H h I i K k M m N n O o P p Q q S s T t U u V v W w X x Y y Z z'.split(' ')).each{|c, r|
        s = s.gsub('\\"'+r, c)
    }
    'Á á B́ b́ Ć ć D́ d́ É é F́ f́ Ǵ ǵ H́ h́ Í í J́ ȷ́ Ḱ ḱ Ĺ ĺ Ḿ ḿ Ń ń Ó ó Ṕ ṕ Q́ q́ Ŕ ŕ Ś ś T́ t́ Ú ú V́ v́ Ẃ ẃ X́ x́ Ý ý Ź ź'.split(' ').zip(
    'A a B b C c D d E e F f G g H h I i J j K k L l M m N n O o P p Q q R r S s T t U u V v W w X x Y y Z z'.split(' ')).each{|c, r|
        s = s.gsub('\\\''+r, c)
    }
    'A̋ a̋ E̋ e̋ I̋ i̋ M̋ m̋ Ő ő Ű ű'.split(' ').zip(
    'A a E e I i M m O o U u'.split(' ')).each{|c, r|
        s = s.gsub('\\H'+r, c)
    }
    'À à Æ̀ æ̀ È è H̀ h̀ Ì ì K̀ k̀ M̀ m̀ Ǹ ǹ Ò ò R̀ r̀ S̀ s̀ T̀ t̀ Ù ù V̀ v̀ Ẁ ẁ X̀ x̀ Ỳ ỳ Z̀ z̀'.split(' ').zip(
    'A a Æ æ E e H h I i K k M m N n O o R r S s T t U u V v W w X x Y y Z z'.split(' ')).each{|c, r|
        s = s.gsub('\\`'+r, c)
    }
    'Â â B̂ b̂ Ĉ ĉ D̂ d̂ Ê ê Ĝ ĝ Ĥ ĥ Î î Ĵ ĵ K̂ k̂ L̂ l̂ M̂ m̂ N̂ n̂ Ô ô R̂ r̂ Ŝ ŝ T̂ t̂ Û û V̂ v̂ Ŵ ŵ X̂ x̂ Ŷ ŷ Ẑ ẑ'.split(' ').zip(
    'A a B b C c D d E e G g H h I i J j K k L l M m N n O o R r S s T t U u V v W w X x Y y Z z'.split(' ')).each{|c, r|
        s = s.gsub('\\^'+r, c)
    }
    'Ǎ ǎ B̌ b̌ Č č Ď ď Ě ě F̌ f̌ Ǧ ǧ Ȟ ȟ Ǐ ǐ J̌ ǰ Ǩ ǩ Ľ ľ M̌ m̌ Ň ň Ǒ ǒ P̌ p̌ Q̌ q̌ Ř ř Š š Ť ť Ǔ ǔ V̌ v̌ W̌ w̌ X̌ x̌ Y̌ y̌ Ž ž'.split(' ').zip(
    'A a B b C c D d E e F f G g H h I i J j K k L l M m N n O o P p Q q R r S s T t U u V v W w X x Y y Z z'.split(' ')).each{|c, r|
        s = s.gsub('\\v'+r, c)
    }
    'Ă ă C̆ c̆ Ĕ ĕ Ğ ğ Ĭ ĭ K̆ k̆ M̆ m̆ N̆ n̆ Ŏ ŏ P̆ p̆ R̆ r̆ T̆ t̆ Ŭ ŭ V̆ v̆ X̆ x̆ Y̆ y̆'.split(' ').zip(
    'A a C c E e G g I i K k M m N n O o P p R r T t U u V v X x Y y'.split(' ')).each{|c, r|
        s = s.gsub('\\u'+r, c)
    }
    'A̧ a̧ B̧ b̧ Ç ç Ḑ ḑ Ȩ ȩ Ģ ģ Ḩ ḩ I̧ i̧ Ķ ķ Ļ ļ M̧ m̧ Ņ ņ O̧ o̧ Q̧ q̧ Ŗ ŗ Ş ş Ţ ţ U̧ u̧ X̧ x̧ Z̧ z̧'.split(' ').zip(
    'A a B b C c D d E e G g H h I i K k L l M m N n O o Q q R r S s T t U u X x Z z'.split(' ')).each{|c, r|
        s = s.gsub('\\c'+r, c)
    }
    'Ȧ ȧ Ḃ ḃ Ċ ċ Ḋ ḋ Ė ė Ḟ ḟ Ġ ġ Ḣ ḣ İ i̇̀ K̇ k̇ L̇ l̇ Ṁ ṁ Ṅ ṅ Ȯ ȯ Ṗ ṗ Q̇ q̇ Ṙ ṙ Ṡ ṡ Ṫ ṫ U̇ u̇ V̇ v̇ Ẇ ẇ Ẋ ẋ Ẏ ẏ Ż ż'.split(' ').zip(
    'A a B b C c D d E e F f G g H h I i K k L l M m N n O o P p Q q R r S s T t U u V v W w X x Y y Z z'.split(' ')).each{|c, r|
        s = s.gsub('\\.'+r, c)
    }
    'Ạ ạ Ḅ ḅ C̣ c̣ Ḍ ḍ Ẹ ẹ F̣ f̣ G̣ g̣ Ḥ ḥ Ị ị J̣ j̣ Ḳ ḳ Ḷ ḷ Ṃ ṃ Ṇ ṇ Ọ ọ P̣ p̣ Q̣ q̣ Ṛ ṛ Ṣ ṣ Ṭ ṭ Ụ ụ Ṿ ṿ Ẉ ẉ X̣ x̣ Ỵ ỵ Ẓ ẓ'.split(' ').zip(
    'A a B b C c D d E e F f G g H h I i J j K k L l M m N n O o P p Q q R r S s T t U u V v W w X x Y y Z z'.split(' ')).each{|c, r|
        s = s.gsub('\\d'+r, c)
    }
    'Ą ą Ę ę Į į Ǫ ǫ Ų ų Y̨ y̨'.split(' ').zip(
    'A a E e I i O o U u Y y'.split(' ')).each{|c, r|
        s = s.gsub('\\k'+r, c)
    }
    'Ã ã Ẽ ẽ Ĩ ĩ Ñ ñ Õ õ Ũ ũ Ṽ ṽ Ỹ ỹ'.split(' ').zip(
    'A a E e I i N n O o U u V v Y y'.split(' ')).each{|c, r|
        s = s.gsub('\\~'+r, c)
    }
    'Ā ā B̄ b̄ C̄ c̄ D̄ d̄ Ē ē Ḡ ḡ Ī ī J̄ j̄ K̄ k̄ M̄ m̄ N̄ n̄ Ō ō P̄ p̄ Q̄ q̄ R̄ r̄ S̄ s̄ T̄ t̄ Ū ū V̄ v̄ W̄ w̄ X̄ x̄ Ȳ ȳ Z̄ z̄'.split(' ').zip(
    'A a B b C c D d E e G g I i J j K k M m N n O o P p Q q R r S s T t U u V v W w X x Y y Z z'.split(' ')).each{|c, r|
        s = s.gsub('\\='+r, c)
    }
    'A̱ a̱ Ḇ ḇ C̱ c̱ Ḏ ḏ E̱ e̱ G̱ g̱ H̱ ẖ I̱ i̱ J̱ j̱ Ḵ ḵ Ḻ ḻ M̱ m̱ Ṉ ṉ O̱ o̱ P̱ p̱ Ṟ ṟ S̱ s̱ Ṯ ṯ U̱ u̱ X̱ x̱ Y̱ y̱ Ẕ ẕ'.split(' ').zip(
    'A a B b C c D d E e G g H h I i J j K k L l M m N n O o P p R r S s T t U u X x Y y Z z'.split(' ')).each{|c, r|
        s = s.gsub('\\b'+r, c)
    }
    'Å å D̊ d̊ E̊ e̊ G̊ g̊ I̊ i̊ J̊ j̊ O̊ o̊ Q̊ q̊ S̊ s̊ Ů ů V̊ v̊ W̊ ẘ X̊ x̊ Y̊ ẙ'.split(' ').zip(
    'A a d d E e G g I i J j O o Q q S s U u V v W w X x Y y'.split(' ')).each{|c, r|
        s = s.gsub('\\b'+r, c)
    }
    s = s.gsub('\\l', 'ł')
    s = s.gsub('\\L', 'Ł')
    s = s.gsub('\\o', 'ø')
    s = s.gsub('\\O', 'Ø')
    s = s.gsub('\\i', 'ı')
    s = s.gsub('\\j', 'ȷ')
    s = s.gsub('\\ss', 'ß')
    return s
end

module Pluto
class Formatter
    alias_method :old_make_for, :make_for
    def make_for(site_key, manifest_name, output_path)
        sanitize_stored_items!
        old_make_for(site_key, manifest_name, output_path)
    end
end
class FeedFetcherCondGetWithCache
    alias_method :old_fetch, :fetch
    def fetch(feed_rec)
        text = old_fetch(feed_rec)
        if feed_rec.location == 'arxiv-rss' then
            text = quote_dc_creators(text)
        end
        return text
    end
end
module Model
class Feed < ActiveRecord::Base
    alias_method :old_deep_update_from_struct!, :deep_update_from_struct!
    def deep_update_from_struct!(data)
        if self.location == 'arxiv-rss2' then
            puts data.inspect
            date = data.published
            data.items.select {|item| item.id.end_with?('v1')}
            data.items.each do |item|
                item.published = date
                item.updated = date
                # remove first line
                item.summary = item.summary.split("\n")[1..-1].join("\n")
                # remove the beginning word abstract
                item.summary = item.summary[10..-1]
                authors = item.authors[0].text.split(', ').map{|author| replace_latex_accents(author)}.map{|author| author_link(author)}
                item.summary = '<p class="arxiv-authors"><b>Authors:</b> ' + authors.join(', ') + '</p>' +
                                 item.summary
            end
        elsif self.location == 'arxiv-api' then
            data.items = data.items.select {|item| item.id.end_with?('v1')}
            data.items.each do |item|
                # convert to eastern time
                date = item.published.in_time_zone('Eastern Time (US & Canada)')
                # if time is before 2pm, then add a day
                if date.hour >= 14 then
                    date = date + 1.day
                end
                date = date.change(hour: 20, min: 0, sec: 0)
                if date.wday == 0 then
                    date = date + 1.day
                elsif date.wday == 5 then
                    date = date + 2.day
                elsif date.wday == 6 then
                    date = date + 2.day
                end
                # convert back to UTC
                date = date.in_time_zone('UTC')
                item.published = date
                item.updated = date
                item.published_local = date
                item.summary = '<p class="arxiv-authors"><b>Authors:</b> ' + item.authors.map{|author| author_link(author)}.join(", ") + '</p>' +
                               item.summary
            end
        elsif self.location == 'arxiv-rss' then
            data.items = data.items.select {|item| item.id.end_with?('v1')}
            date = data.published
            data.items.each do |item|
                item.published = date
                item.updated = date
                item.summary = '<p class="arxiv-authors"><b>Authors:</b> ' + CGI.escapeHTML(item.authors[0].text.to_s) + '</p>' +
                               item.summary
            end
        else
            data.items.each do |item|
                if !item.authors.nil? && !item.authors.empty? then
                    authors = CGI.escapeHTML(item.authors.join(", "))
                    if !item.content.nil? then
                        item.content = item.content + '<p class="authors">By '+authors+'</p>'
                    elsif !item.summary.nil? then
                        item.summary = item.summary + '<p class="authors">By '+authors+'</p>'
                    end
                end
                item.updated = item.published
            end
        end
        data.items.each do |item|
            if !item.content.nil? then
                item.content = globalize_imgs(item.content, item.url)
            end
            if !item.summary.nil? then
                item.summary = globalize_imgs(item.summary, item.url)
            end
            if item.published then
                if item.published > Time.now then
                    # set it to a ten days ago
                    item.published = Time.now - 10.days
                end
            end
            if item.updated then
                if item.updated > Time.now then
                    # set it to a ten days ago
                    item.updated = Time.now - 10.days
                end
            end
        end
        old_deep_update_from_struct!(data)
    end
end
end
end

Pluto.main if __FILE__ == $0
