-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
set language us_english;
select datediff(day, '20250101', convert(datetime, '01/02/2025')) as EnAnglais;
set language french;
select datediff(day, '20250101', convert(datetime, '01/02/2025')) as EnFrancais;
set language us_english;
GO
