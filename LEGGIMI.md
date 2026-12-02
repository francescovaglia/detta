# Detta

Dettatura per Mac: tieni premuto **⌃Spazio** (Control + Spazio), parla, lascia il tasto, e il
testo compare dove c'è il cursore, in qualunque app. Capisce l'italiano e le altre lingue da sé.

## Installare

1. Scarica `Detta.zip` dall'[ultima release](https://github.com/francescovaglia/detta/releases/latest), aprilo e trascina `Detta.app` nella cartella **Applicazioni**. È firmata e notarizzata da Apple, quindi si apre senza avvisi.
   Aprila: compare un'icona a forma di microfono nella barra in alto. Detta vive lì, non ha una finestra.
2. Al primo avvio macOS chiede due permessi, entrambi necessari:
   - **Microfono**, per sentirti;
   - **Accessibilità** (Impostazioni di Sistema › Privacy e sicurezza › Accessibilità, attiva
     Detta), per il tasto e per scrivere il testo nell'app in cui sei.

   Lo stato dei due permessi si vede in Detta › Settings › General.
3. **⌃Spazio di solito cambia la lingua della tastiera.** Se succede, spegnilo in Impostazioni di
   Sistema › Tastiera › Abbreviazioni da tastiera › Sorgenti di input.

## Le chiavi (gratis)

Detta manda l'audio a un servizio di trascrizione, e servono le tue chiavi. Si incollano in
Detta › Settings › General e restano nel Portachiavi del Mac.

- **Groq** (obbligatoria): crea un account su [console.groq.com](https://console.groq.com/keys)
  e una chiave (comincia con `gsk_`). Il piano gratuito basta per l'uso normale.
- **ElevenLabs** (facoltativa, consigliata): più precisa e più veloce, perché trascrive mentre
  parli. Account gratuito su [elevenlabs.io](https://elevenlabs.io/app/settings/api-keys), poi una
  chiave limitata al solo **Speech to Text** (comincia con `sk_`). Poi in Settings › General ›
  Transcribe scegli **ElevenLabs Scribe, live**. Se ElevenLabs non risponde, Detta usa Groq da sola.

Senza ElevenLabs, Transcribe parte sul riconoscimento di Apple, sul Mac stesso: niente costi, ma
sbaglia di più. Groq resta il ripiego e fa la riscrittura dove serve.

## I tasti

Le scorciatoie stanno in Detta › Settings › General › Shortcuts: di serie c'è **⌃Spazio**, e se ne possono aggiungere altre (Fn, un tasto F, qualunque combinazione con ⌃, ⌥ o ⌘). Funzionano tutte allo stesso modo:

- **tenuta premuta**: detta finché la tieni;
- **un tocco**: la registrazione resta accesa fino alla pressione successiva;
- **con ⌥**: Scribe, cioè dai un'istruzione invece di dettare («rispondi che arrivo alle otto») e Detta scrive il testo;
- **con ⌘**: il testo così come l'hai detto, senza ritocchi;
- **esc**: butta via la registrazione.

Le ultime cinque dettature restano nel menu dell'icona, sotto **Recent**.

Le parole che correggi due volte a mano dopo una dettatura Detta le impara da sola. Il
vocabolario sta in `~/Library/Application Support/Detta/vocabulary.json`.

## Modificarla

Il codice è su [GitHub](https://github.com/francescovaglia/detta) (Swift e SwiftUI). Per compilarlo serve **Xcode**, gratis
sull'App Store; poi, dal Terminale, nella cartella del codice:

```sh
make check   # controlli veloci
make run     # compila e apre la versione di prova
```

Firma e team in Xcode vanno cambiati con i tuoi (Detta › Signing & Capabilities), se no non
compila. Il funzionamento è spiegato in `README.md`. Un modo comodo per cambiarla senza
conoscere Swift è aprire la cartella con [Claude Code](https://claude.com/claude-code) e
chiedere quello che vuoi.
