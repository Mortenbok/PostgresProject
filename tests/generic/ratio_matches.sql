{% test ratio_matches(model, column_name, numerator, denominator, precision=3) %}
-- Fails for every row where a stored ratio column does not equal
-- round(numerator / denominator, precision). A zero denominator must give null.
-- Keeps report ratios honest: the parts are stored next to the ratio, so any
-- tool can re-aggregate as sum(numerator) / sum(denominator).
select *
from {{ model }}
where {{ column_name }} is distinct from
      round(({{ numerator }})::numeric / nullif({{ denominator }}, 0), {{ precision }})
{% endtest %}
