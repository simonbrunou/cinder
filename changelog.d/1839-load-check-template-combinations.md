### Internal
- **The Cardigann load check renders a selector template under each mix of blank and set
  variables it names, up to six of the variables its check sets (#1839).** `LoadCheck.check/2`
  rendered each rows or field selector template that does not read `.Result`, each download and
  `infohash` selector template, each `.Result` field template on a copy whose every search path
  answers HTML and whose `.Result` chain stays within the rounds `Rows.result_rounds/1` allows,
  and each JSON path or XML selector template, twice: every variable blank, then every one set.
  It now renders it under each combination of blank and set for the variables of that check
  that it names (`Template.variables/1`), every other variable blank. So a template that renders
  a selector the check refuses only with one variable set and another blank now reads not
  supported, where it added no code before. A branch that only a specific value reaches, such as
  `{{ if eq .Config.sort "seeders" }}`, stays unchecked. A template of those that names more than
  six of the variables its check sets is not rendered. As a selector it reads
  `{:selector, :template_variables}`, which `DefinitionText` names in English and French, unless
  the copy's parser worker fails and its code stands for every selector. As a JSON path it reads
  `{:json, :path}`, and as an XML selector `{:xml_selector, :invalid}`. A name the check does not
  set counts toward no cap. One other than `.True`, `.False` and `.Today.Year`, which the
  template engine sets itself, still fails each rendering that reaches it. The loader raised its
  revision to 13.
