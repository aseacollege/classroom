# DB 구조와 데이터 연동

```mermaid
erDiagram
  cr_facilities ||--o{ cr_sources : maps
  cr_facilities ||--o{ cr_events : uses
  cr_terms ||--o{ cr_events : groups
  cr_imports ||--o{ cr_events : approves
  cr_history }o--|| cr_events : records
  cr_sources }o--|| tt_state : links
  cr_sources }o--|| reservations : links
```

| 테이블 | 용도 |
|---|---|
| cr_facilities | 건물·층·호실·유형·정원·면적·추가 속성 JSON, 낙관적 잠금 version |
| cr_sources | 기존 시스템 시설 ID·명칭과 신규 시설의 연결 관계 |
| cr_terms | 학기·방학 등 운영 구간, 실제 시작·종료일 |
| cr_events | 신규 예약, 시설·구간 FK, 시작·종료, 제목, 담당, 추가 속성, 상태, version |
| cr_imports | 업로드 전체 시트 원본, 분석 초안, 대기·반영·반려 상태, 승인 표시명 |
| cr_history | 변경 전후 데이터 및 입력 작업자명, 누적 이력 |
| cr_settings | API 키 암호문과 모델·호출 한도, 클라이언트 직접 접근 불가 |
| cr_live_events | 신규 예약 + 기존 시간표의 실제 수업 교시 + 기존 유효 예약을 합친 실시간 뷰 |

건물·층은 시설 문서에 보관하며 식별 ID로 서로 다른 건물의 같은 호수를 구분합니다. 건물별 추가 메타데이터가 필요해지면 별도 건물·층 마스터로 정규화할 수 있습니다. 원본 값과 기존 시스템의 명칭은 각각 보존합니다.

외부 원본은 일괄 복사 대신 실시간 연동합니다. 기존 원본 변경 이력은 기존 시스템에서, 새 서비스에서 수행한 변경은 cr_history에서 관리합니다. 시간은 한국 표준시 기준의 로컬 날짜·시간을 사용합니다.

모든 신규 테이블에 RLS를 적용하고 익명·일반 인증 역할의 직접 권한을 회수했습니다. Edge Function은 공개 협업 요청을 서버에서 검증해 실행합니다. 승인, 예약 충돌 검사, 생성과 이력 저장은 동일 DB 트랜잭션으로 처리합니다.
```
